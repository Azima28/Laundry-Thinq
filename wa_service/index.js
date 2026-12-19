/**
 * Smart Laundry v2 - WhatsApp Notification Service
 * 
 * A standalone Node.js microservice that provides REST API endpoints
 * for sending WhatsApp messages using whatsapp-web.js library.
 * 
 * The Python server communicates with this service to send
 * automated WhatsApp notifications to customers.
 * 
 * Endpoints:
 *   GET  /status  - Check WA connection status
 *   POST /send    - Send a WhatsApp message
 *   GET  /qr      - Get QR code image for login (base64)
 */

const express = require('express');
const { Client, LocalAuth, Poll } = require('whatsapp-web.js');
const qrcode = require('qrcode-terminal');
const QRCode = require('qrcode');
const path = require('path');
const fs = require('fs');
const http = require('http');
const { execFile } = require('child_process');
let WWebLoadUtils = null;
let WWebClientInfo = null;
let WWebInterfaceController = null;
try {
    WWebLoadUtils = require('whatsapp-web.js/src/util/Injected/Utils').LoadUtils;
    WWebClientInfo = require('whatsapp-web.js/src/structures/ClientInfo');
    WWebInterfaceController = require('whatsapp-web.js/src/util/InterfaceController');
} catch (_) {}

process.on('unhandledRejection', (reason) => {
    const msg = reason && reason.message ? reason.message : String(reason);
    console.error('[WA] Unhandled promise rejection (caught safely):', msg);
});

const {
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
} = require('./lifecycle_policy');

// State for testing poll vote
let latestVote = {
    sender: null,
    selected: null,
    timestamp: null
};

// Centralized AppData resolver to ensure 100% full read/write permission on Windows without UAC blocks
function resolveAppDataDir(subDir = '') {
    if (process.env.APPDATA) {
        const d = path.join(process.env.APPDATA, 'SmartLaundry', subDir);
        if (!fs.existsSync(d)) {
            try { fs.mkdirSync(d, { recursive: true }); } catch (_) {}
        }
        return d;
    }
    return path.join(__dirname, subDir);
}

const AUTH_DATA_PATH = resolveAppDataDir('wa_auth');
const FLAG_PATH = path.join(AUTH_DATA_PATH, 'authenticated.flag');

// Migrate legacy auth from __dirname if it exists and AppData is empty
try {
    const legacyAuth = path.join(__dirname, '.wwebjs_auth');
    if (fs.existsSync(legacyAuth) && !fs.existsSync(path.join(AUTH_DATA_PATH, 'session'))) {
        console.log('[WA] Migrating legacy session to AppData...');
        if (fs.cpSync) {
            fs.cpSync(legacyAuth, AUTH_DATA_PATH, { recursive: true });
        }
    }
} catch (e) {
    console.error('[WA] Session migration notice:', e.message);
}

function hasSavedSession() {
    return fs.existsSync(FLAG_PATH);
}

function markAuthenticated(auth) {
    try {
        if (auth) {
            const dir = path.dirname(FLAG_PATH);
            if (!fs.existsSync(dir)) {
                fs.mkdirSync(dir, { recursive: true });
            }
            fs.writeFileSync(FLAG_PATH, 'true');
        } else if (fs.existsSync(FLAG_PATH)) {
            try { fs.unlinkSync(FLAG_PATH); } catch (_) {}
        }
    } catch (e) {
        console.error('[WA] Error updating auth flag:', e.message);
    }
}

async function clearSessionData() {
    console.log('[WA] Purging WhatsApp session files...');
    markAuthenticated(false);
    isReady = false;
    isInitializing = false;
    clientInfo = null;
    currentQR = null;
    currentQRDataUrl = null;
    cdpSession = null;
    cdpWindowId = null;

    // Remove session directory in AppData
    const sessionDir = path.join(AUTH_DATA_PATH, 'session');
    try {
        if (fs.existsSync(sessionDir)) {
            fs.rmSync(sessionDir, { recursive: true, force: true, maxRetries: 3, retryDelay: 300 });
            console.log('[WA] Sesi di AppData/wa_auth/session berhasil dibersihkan.');
        }
    } catch (e) {
        console.error('[WA] Notice cleaning session dir:', e.message);
    }

    // Remove legacy session directory if any
    const legacyDir = path.join(__dirname, '.wwebjs_auth');
    try {
        if (fs.existsSync(legacyDir)) {
            fs.rmSync(legacyDir, { recursive: true, force: true });
        }
    } catch (_) {}
}

async function destroyClientSafely(logoutFirst = false) {
    stopLoginPageWatcher();
    stopReadySyncWatcher();
    const activeClient = client;
    client = null;
    cdpSession = null;
    cdpWindowId = null;
    currentQRDataUrl = null;
    if (!activeClient) return;

    isIntentionalDestroy = true;
    try {
        if (logoutFirst && isReady) {
            await Promise.race([
                activeClient.logout().catch(() => {}),
                new Promise((r) => setTimeout(r, 5000)),
            ]);
        }
    } catch (_) {}
    try {
        await Promise.race([
            activeClient.destroy().catch(() => {}),
            new Promise((r) => setTimeout(r, 8000)),
        ]);
    } catch (_) {}
    // Brief pause so Windows releases Chrome SingletonLock & IndexedDB file handles
    await new Promise((r) => setTimeout(r, 600));
    isIntentionalDestroy = false;
}

async function handleSessionExpired(reason, { clearFiles = true } = {}) {
    if (isHandlingSessionExpiry) {
        console.log(`[WA] Session expiry already being handled (ignoring duplicate: ${reason}).`);
        return;
    }
    const shouldReopenCleanQr = shouldRetryCleanQrOnUserOpen({
        isUserOpen: shouldShowWindowOnReady,
        hasRetriedClean: didCleanRetryForOpenGui,
        errOrReason: reason,
    });
    isHandlingSessionExpiry = true;
    try {
        console.log(`[WA] Session expired / logged out (${reason}). Cleaning up (reopenCleanQr=${shouldReopenCleanQr})...`);
        stopLoginPageWatcher();
        stopReadySyncWatcher();
        if (reconnectTimer) {
            clearTimeout(reconnectTimer);
            reconnectTimer = null;
        }
        isReady = false;
        isInitializing = false;
        clientInfo = null;
        currentQR = null;
        currentQRDataUrl = null;
        needsRelogin = true;
        waState = 'needs_relogin';
        lastDisconnectReason = String(reason || 'SESSION_EXPIRED');
        lastInitError = null;
        reconnectFailures = 0;

        // Clear auth flag FIRST so watchdogs/senders stop attempting auto-launch immediately
        markAuthenticated(false);
        await destroyClientSafely(false);
        if (clearFiles) {
            await clearSessionData();
        }
        if (!shouldReopenCleanQr) {
            console.log('[WA] Standby in needs_relogin mode. No automatic Chrome restart will occur until user clicks "Buka WhatsApp Web".');
        }
    } finally {
        isHandlingSessionExpiry = false;
    }

    if (shouldReopenCleanQr) {
        didCleanRetryForOpenGui = true;
        console.log(`[WA] User opened WA with expired/broken session (${reason}). Opening fresh QR window and waiting for login...`);
        await initializeClient({ showWindow: true, force: true, allowUnlimitedQr: true, isCleanRetry: true });
    }
}

async function executeLogout() {
    console.log('[WA] Executing logout and session cleanup...');
    if (reconnectTimer) {
        clearTimeout(reconnectTimer);
        reconnectTimer = null;
    }
    isDestroying = true;
    try {
        await destroyClientSafely(true);
        await clearSessionData();
        needsRelogin = true;
        waState = 'needs_relogin';
        lastDisconnectReason = 'MANUAL_LOGOUT';
        lastInitError = null;
        reconnectFailures = 0;
        lastInitAttemptAt = 0;
        return true;
    } finally {
        isDestroying = false;
    }
}

// Track service start time to filter out stale/historical messages on relog
let serviceStartTime = Math.floor(Date.now() / 1000);

// Maps to track chatbot cooldown states
const welcomePollCooldown = new Map();
const staffChatCooldown = new Map();
const userMenuState = new Map();

// Set to track message IDs sent automatically by the bot/system
const botSentMessageIds = new Set();

// Set to track poll message IDs that have already been responded to (to allow only 1 vote per poll bubble)
const processedPollIds = new Set();

// Set to track active bot send operations to prevent race conditions in message_create
const activeSends = new Set();

// Map to track active polls that we need to check manually via getPollVotes (Key: pollId, Value: { chatId, sender, config, createdAt })
const activePollsToMonitor = new Map();

// Resolves both clean phone number and clean LID for a user/contact
async function resolveIdentities(target) {
    let cleanPhone = null;
    let cleanLid = null;
    try {
        let contact = null;
        if (target && target.getContact) {
            contact = await target.getContact();
        } else if (target && typeof target === 'object' && target.voter) {
            contact = await client.getContactById(target.voter);
        } else if (typeof target === 'string') {
            contact = await client.getContactById(target);
        }
        
        if (contact) {
            const user = contact.id?.user || '';
            const isLid = contact.id?.server === 'lid' || user.length > 14;
            if (isLid) {
                cleanLid = user;
            } else {
                cleanPhone = user;
            }
            if (contact.number) {
                if (contact.number.length <= 14) {
                    cleanPhone = contact.number;
                } else {
                    cleanLid = contact.number;
                }
            }
        }
    } catch (e) {
        // Heuristics handle fail cases
    }
    
    // Heuristic fallbacks
    if (typeof target === 'string') {
        const raw = target.replace('@c.us', '').replace('@lid', '');
        if (raw.length > 14) {
            cleanLid = cleanLid || raw;
        } else {
            cleanPhone = cleanPhone || raw;
        }
    } else if (target && target.from) {
        const raw = target.from.replace('@c.us', '').replace('@lid', '');
        if (raw.length > 14) {
            cleanLid = cleanLid || raw;
        } else {
            cleanPhone = cleanPhone || raw;
        }
    }
    
    return {
        phone: cleanPhone,
        lid: cleanLid
    };
}

// Helper to get state by phone or lid JID identities
function getUserState(identities) {
    if (!identities) return null;
    let state = null;
    if (identities.phone) state = userMenuState.get(identities.phone);
    if (!state && identities.lid) state = userMenuState.get(identities.lid);
    return state;
}

// Helper to save state under both phone and lid JID identities
function saveUserState(identities, state) {
    if (!identities) return;
    if (identities.phone) userMenuState.set(identities.phone, state);
    if (identities.lid) userMenuState.set(identities.lid, state);
}

// Helper to send a message and register its ID to botSentMessageIds
async function sendBotMessage(chatId, content) {
    const cleanChatId = chatId.replace('@c.us', '').replace('@lid', '');
    activeSends.add(chatId);
    activeSends.add(cleanChatId);
    try {
        const msg = await client.sendMessage(chatId, content);
        if (msg && msg.id) {
            const rawId = typeof msg.id === 'object' ? (msg.id.id || msg.id._serialized) : String(msg.id);
            if (rawId) {
                botSentMessageIds.add(rawId);
                // Limit Set size to prevent memory growth
                if (botSentMessageIds.size > 1000) {
                    const firstKey = botSentMessageIds.values().next().value;
                    botSentMessageIds.delete(firstKey);
                }
            }
        }
        return msg || { success: true };
    } catch (e) {
        console.error('[Chatbot] Error in sendBotMessage:', e.message);
        throw e;
    } finally {
        setTimeout(() => {
            activeSends.delete(chatId);
            activeSends.delete(cleanChatId);
        }, 3000);
    }
}

// Helper to open chat window in Puppeteer to ensure WhatsApp Web subscribes to poll vote events
// NOTE: For @lid contacts this triggers a non-fatal IDB error (bulkGet on Table: message),
// but opening the chat IS necessary for WA Web to process and store incoming poll vote notifications.
function openChatWindowSafely(chatId) {
    if (!client || !client.interface) return;
    client.interface.openChatWindow(chatId).then(() => {
        console.log(`[Chatbot] Focus window set to chat: ${chatId}`);
    }).catch(e => {
        // Suppress common non-fatal errors for @lid contacts
        if (!e.message.includes('No LID') && !e.message.includes('lid_not_found')) {
            console.error('[Chatbot] Error focusing chat window:', e.message);
        }
    });
}

// XOR decrypt function matching python's xor_decrypt
function xorDecrypt(encodedStr, key = "AzimaSecretKey2026") {
    try {
        const xorBytes = Buffer.from(encodedStr, 'base64');
        const keyBytes = Buffer.from(key, 'utf-8');
        const keyLen = keyBytes.length;
        const decryptedBytes = Buffer.alloc(xorBytes.length);
        for (let i = 0; i < xorBytes.length; i++) {
            decryptedBytes[i] = xorBytes[i] ^ keyBytes[i % keyLen];
        }
        return decryptedBytes.toString('utf-8');
    } catch (e) {
        return encodedStr;
    }
}

// Helper to load config.json dynamically
function loadConfig() {
    try {
        const appDataConfig = path.join(process.env.APPDATA || '', 'SmartLaundry', 'config.json');
        const localConfig = path.join(__dirname, '..', 'config.json');
        const configPath = fs.existsSync(appDataConfig) ? appDataConfig : localConfig;
        if (fs.existsSync(configPath)) {
            const raw = fs.readFileSync(configPath, 'utf8').trim();
            if (!raw) {
                return {};
            }
            if (raw.startsWith('{')) {
                return JSON.parse(raw);
            }
            const decrypted = xorDecrypt(raw);
            return JSON.parse(decrypted);
        }
    } catch (e) {
        console.error('[WA] Error reading config.json:', e.message);
    }
    return {};
}

// Helper to fetch customer status from Python backend
function fetchStatusCucian(phone, serviceType, callback) {
    const config = loadConfig();
    const port = config.api_port || 5001;
    const url = `http://127.0.0.1:${port}/api/wa/chatbot/status-cucian?phone=${phone}&service_type=${serviceType}`;

    http.get(url, (res) => {
        let data = '';
        res.on('data', (chunk) => {
            data += chunk;
        });
        res.on('end', () => {
            try {
                const parsed = JSON.parse(data);
                callback(null, parsed.message);
            } catch (e) {
                callback(e);
            }
        });
    }).on('error', (err) => {
        callback(err);
    });
}

// --- Parent Watchdog Setup ---
const parentPidArg = process.argv.find(arg => arg.startsWith('--parent-pid='));
if (parentPidArg) {
    const parentPid = parseInt(parentPidArg.split('=')[1], 10);
    if (!isNaN(parentPid)) {
        console.log(`[Watchdog] Memulai pemantauan PID induk: ${parentPid}`);
        setInterval(() => {
            try {
                process.kill(parentPid, 0);
            } catch (e) {
                if (e.code === 'ESRCH') {
                    console.log("[Watchdog] Proses induk tidak ditemukan/keluar. Menutup browser WA & mengakhiri Node...");
                    gracefulExit('PARENT_EXITED');
                }
            }
        }, 2000);
    }
}

const app = express();
app.use(express.json());

const PORT = process.env.PORT || 3000;

// --- WhatsApp Client Setup ---
let isInitializing = false;
let isReady = false;
let isDestroying = false;
let isHandlingSessionExpiry = false;
let needsRelogin = false;
let waState = 'idle'; // 'idle' | 'initializing' | 'qr_ready' | 'ready' | 'needs_relogin' | 'error'
let lastDisconnectReason = null;
let lastInitError = null;
let lastInitAttemptAt = 0;
let currentQR = null;
let currentQRDataUrl = null;
let clientInfo = null;
let lastRequestTime = 0;

function findBrowserExecutable() {
    const candidatePaths = [
        'C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe',
        'C:\\Program Files (x86)\\Google\\Chrome\\Application\\chrome.exe',
        'C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe',
        'C:\\Program Files\\Microsoft\\Edge\\Application\\msedge.exe',
        'C:\\Program Files\\BraveSoftware\\Brave-Browser\\Application\\brave.exe',
        'C:\\Program Files (x86)\\BraveSoftware\\Brave-Browser\\Application\\brave.exe',
        (process.env.LOCALAPPDATA ? path.join(process.env.LOCALAPPDATA, 'Google', 'Chrome', 'Application', 'chrome.exe') : null),
        (process.env.LOCALAPPDATA ? path.join(process.env.LOCALAPPDATA, 'Microsoft', 'Edge', 'Application', 'msedge.exe') : null),
        (process.env.PROGRAMFILES ? path.join(process.env.PROGRAMFILES, 'Google', 'Chrome', 'Application', 'chrome.exe') : null),
        (process.env.PROGRAMFILES ? path.join(process.env.PROGRAMFILES, 'Microsoft', 'Edge', 'Application', 'msedge.exe') : null),
        (process.env['ProgramFiles(x86)'] ? path.join(process.env['ProgramFiles(x86)'], 'Microsoft', 'Edge', 'Application', 'msedge.exe') : null),
        (process.env['ProgramFiles(x86)'] ? path.join(process.env['ProgramFiles(x86)'], 'Google', 'Chrome', 'Application', 'chrome.exe') : null),
        (process.env['PROGRAMFILES(X86)'] ? path.join(process.env['PROGRAMFILES(X86)'], 'Microsoft', 'Edge', 'Application', 'msedge.exe') : null),
        (process.env['PROGRAMFILES(X86)'] ? path.join(process.env['PROGRAMFILES(X86)'], 'Google', 'Chrome', 'Application', 'chrome.exe') : null),
    ].filter(Boolean);

    for (const p of candidatePaths) {
        if (fs.existsSync(p)) {
            console.log(`[Puppeteer] Using native Windows browser executable: ${p}`);
            return p;
        }
    }
    return undefined;
}

const browserExecutable = findBrowserExecutable();

let client = null;
let cdpSession = null;
let cdpWindowId = null;

async function getCdpSession() {
    if (!client || !client.pupPage) return null;
    try {
        if (!cdpSession || client.pupPage.isClosed()) {
            cdpSession = await client.pupPage.target().createCDPSession();
            const res = await cdpSession.send('Browser.getWindowForTarget');
            cdpWindowId = res.windowId;
        }
        return { session: cdpSession, windowId: cdpWindowId };
    } catch (_) {
        cdpSession = null;
        cdpWindowId = null;
        return null;
    }
}

async function hideWhatsAppWindow() {
    try {
        const cdp = await getCdpSession();
        if (cdp) {
            await cdp.session.send('Browser.setWindowBounds', {
                windowId: cdp.windowId,
                bounds: { windowState: 'minimized' }
            });
            console.log('[WA GUI] Jendela WhatsApp Web diminimalkan ke background (layanan tetap aktif).');
        }
    } catch (err) {
        console.error('[WA GUI] Gagal meminimalkan jendela via CDP:', err.message);
    }
}

async function showWhatsAppWindow() {
    try {
        const cdp = await getCdpSession();
        if (cdp) {
            await cdp.session.send('Browser.setWindowBounds', {
                windowId: cdp.windowId,
                bounds: { windowState: 'normal' }
            });
        }
        if (client && client.pupPage) {
            await client.pupPage.bringToFront().catch(() => {});
        }
        console.log('[WA GUI] Jendela WhatsApp Web dipulihkan dan ditampilkan di depan.');
    } catch (err) {
        console.error('[WA GUI] Gagal menampilkan jendela via CDP:', err.message);
    }
}

function createNewClient({ allowUnlimitedQr = false } = {}) {
    currentClientHasUnlimitedQr = Boolean(allowUnlimitedQr);
    console.log(`[WA] Creating fresh WhatsApp Client instance (live WA Web + native browser UA, qrMaxRetries=${allowUnlimitedQr ? 0 : 5})...`);
    const newClient = new Client({
        authStrategy: new LocalAuth({
            dataPath: AUTH_DATA_PATH
        }),
        userAgent: false,
        qrMaxRetries: allowUnlimitedQr ? 0 : 5,
        authTimeoutMs: 60000,
        webVersionCache: {
            type: 'none',
        },
        puppeteer: {
            headless: false,
            executablePath: browserExecutable,
            defaultViewport: null,
            args: [
                '--no-sandbox',
                '--disable-setuid-sandbox',
                '--disable-dev-shm-usage',
                '--no-first-run',
                '--window-size=1200,800',
                '--app=about:blank'
            ]
        }
    });

    bindClientEvents(newClient);
    return newClient;
}

function bindClientEvents(c) {
    c.on('qr', onQrReceived);
    c.on('ready', () => onClientReady(c));
    c.on('vote_update', handleVoteUpdate);
    c.on('message', handleIncomingMessage);
    c.on('message_create', handleMessageCreate);
    c.on('authenticated', onAuthenticated);
    c.on('auth_failure', onAuthFailure);
    c.on('disconnected', onDisconnected);
}

let shouldShowWindowOnReady = false;
let isIntentionalDestroy = false;
let didCleanRetryForOpenGui = false;
let currentClientHasUnlimitedQr = false;
let loginPageWatchTimer = null;
let loginPageWatchBusy = false;
let loginInjectRetries = 0;
let readySyncWatchTimer = null;
let readySyncWatchBusy = false;
let readyRecoveryInFlight = false;
let readySyncTriggerAttempts = 0;
let isShuttingDown = false;
let reconnectTimer = null;
let reconnectFailures = 0;

function stopLoginPageWatcher() {
    if (loginPageWatchTimer) {
        clearInterval(loginPageWatchTimer);
        loginPageWatchTimer = null;
    }
    loginPageWatchBusy = false;
    loginInjectRetries = 0;
}

function stopReadySyncWatcher() {
    if (readySyncWatchTimer) {
        clearInterval(readySyncWatchTimer);
        readySyncWatchTimer = null;
    }
    readySyncWatchBusy = false;
    readySyncTriggerAttempts = 0;
}

async function gracefulExit(reason) {
    if (isShuttingDown) return;
    isShuttingDown = true;
    console.log(`[WA Service] Graceful shutdown (${reason})...`);
    try {
        await Promise.race([
            destroyClientSafely(false),
            new Promise((r) => setTimeout(r, 5000)),
        ]);
    } catch (_) {}
    process.exit(0);
}

/**
 * Kills ONLY orphaned Chromium/Edge/Brave processes that still hold a lock on SmartLaundry's
 * dedicated `wa_auth\session` userDataDir (never touches the user's personal browser windows).
 */
async function cleanupOrphanedSessionBrowsers(sessionDir) {
    if (process.platform !== 'win32' || !sessionDir) return;
    const normalizedDir = path.resolve(sessionDir);
    if (!fs.existsSync(normalizedDir)) return;

    const psScript = [
        '$target = $env:SL_WA_SESSION_DIR;',
        'if (-not $target) { exit 0 }',
        '$tLow = $target.ToLowerInvariant();',
        '$killed = 0;',
        'Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {',
        '  $_.Name -match "^(chrome|msedge|brave|chromium)\\.exe$" -and $_.CommandLine -and $_.CommandLine.ToLowerInvariant().Contains($tLow)',
        '} | ForEach-Object {',
        '  Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue;',
        '  $killed++;',
        '};',
        'Write-Output $killed;',
    ].join(' ');

    const killedCount = await new Promise((resolve) => {
        execFile(
            'powershell.exe',
            ['-NoProfile', '-NonInteractive', '-WindowStyle', 'Hidden', '-Command', psScript],
            {
                timeout: 4500,
                windowsHide: true,
                env: { ...process.env, SL_WA_SESSION_DIR: normalizedDir },
            },
            (err, stdout) => {
                if (err) return resolve(0);
                const parsed = parseInt(String(stdout || '0').trim(), 10);
                resolve(Number.isFinite(parsed) ? parsed : 0);
            }
        );
    });

    if (killedCount > 0) {
        console.log(`[WA] Membersihkan ${killedCount} proses browser orphan yang mengunci profil sesi WA...`);
        await new Promise((r) => setTimeout(r, 500));
    }

    for (const lockName of ['SingletonLock', 'SingletonSocket', 'SingletonCookie']) {
        const lockPath = path.join(normalizedDir, lockName);
        try {
            if (fs.existsSync(lockPath)) {
                fs.unlinkSync(lockPath);
            }
        } catch (_) {}
    }
}

async function probeClientReadiness(activeClient) {
    if (!activeClient || !activeClient.pupBrowser || !activeClient.pupBrowser.isConnected() || !activeClient.pupPage || activeClient.pupPage.isClosed()) {
        return {
            alive: false,
            url: '',
            socketState: null,
            hasSynced: false,
            hasWWebJS: false,
            hasOnSyncedFn: false,
            hasPaneSide: false,
            hasQrCanvas: false,
            qrDataUrl: null,
        };
    }
    try {
        const res = await activeClient.pupPage.evaluate(() => {
            const url = location.href || '';
            let socketState = null;
            let hasSynced = false;
            try {
                const m = window.require && window.require('WAWebSocketModel');
                if (m && m.Socket) {
                    socketState = m.Socket.state || null;
                    hasSynced = Boolean(m.Socket.hasSynced);
                }
            } catch (_) {}

            const hasWWebJS = typeof window.WWebJS !== 'undefined';
            const hasOnSyncedFn = typeof window.onAppStateHasSyncedEvent === 'function';
            const hasPaneSide = Boolean(
                document.querySelector('#pane-side, [data-testid="chat-list"], [aria-label="Chat list"], [aria-label="Daftar chat"]')
            );

            let hasQrCanvas = false;
            let qrDataUrl = null;
            if (!hasPaneSide) {
                const canvases = Array.from(document.querySelectorAll('canvas'));
                const best = canvases.find((c) => c.width >= 100 && c.height >= 100) || null;
                if (best) {
                    hasQrCanvas = true;
                    try { qrDataUrl = best.toDataURL('image/png'); } catch (_) {}
                }
            }

            return {
                url,
                socketState,
                hasSynced,
                hasWWebJS,
                hasOnSyncedFn,
                hasPaneSide,
                hasQrCanvas,
                qrDataUrl,
            };
        });
        return { alive: true, ...res };
    } catch (_) {
        return {
            alive: false,
            url: '',
            socketState: null,
            hasSynced: false,
            hasWWebJS: false,
            hasOnSyncedFn: false,
            hasPaneSide: false,
            hasQrCanvas: false,
            qrDataUrl: null,
        };
    }
}

async function fallbackPromoteWWebJSReady(activeClient) {
    if (!activeClient || client !== activeClient || !activeClient.pupPage || activeClient.pupPage.isClosed()) {
        return false;
    }

    let hasWWebJS = await activeClient.pupPage.evaluate(() => typeof window.WWebJS !== 'undefined').catch(() => false);
    if (!hasWWebJS && typeof WWebLoadUtils === 'function') {
        console.log('[WA SyncWatch] Injecting window.WWebJS via fallback LoadUtils...');
        try {
            await activeClient.pupPage.evaluate(WWebLoadUtils);
            const start = Date.now();
            while (Date.now() - start < 10000) {
                hasWWebJS = await activeClient.pupPage.evaluate(() => typeof window.WWebJS !== 'undefined').catch(() => false);
                if (hasWWebJS) break;
                await new Promise((r) => setTimeout(r, 200));
            }
        } catch (err) {
            console.error('[WA SyncWatch] Fallback LoadUtils failed:', err && err.message ? err.message : err);
        }
    }

    if (!hasWWebJS) {
        return false;
    }

    if (!activeClient.info) {
        try {
            const rawInfo = await activeClient.pupPage.evaluate(() => {
                let connData = {};
                try {
                    const connMod = window.require('WAWebConnModel');
                    if (connMod && connMod.Conn && typeof connMod.Conn.serialize === 'function') {
                        connData = connMod.Conn.serialize() || {};
                    }
                } catch (_) {}
                let wid = null;
                try {
                    const meMod = window.require('WAWebUserPrefsMeUser');
                    wid = (meMod.getMaybeMePnUser && meMod.getMaybeMePnUser()) ||
                          (meMod.getMaybeMeLidUser && meMod.getMaybeMeLidUser()) ||
                          null;
                } catch (_) {}
                return { ...connData, wid };
            });
            activeClient.info = WWebClientInfo ? new WWebClientInfo(activeClient, rawInfo) : rawInfo;
        } catch (infoErr) {
            console.log('[WA SyncWatch] Fallback client info notice:', infoErr && infoErr.message ? infoErr.message : infoErr);
            activeClient.info = { wid: null, pushname: null, platform: 'web' };
        }
    }

    if (!activeClient.interface && WWebInterfaceController) {
        try {
            activeClient.interface = new WWebInterfaceController(activeClient);
        } catch (_) {}
    }

    if (!activeClient._smartLaundryFallbackListenersBound && typeof activeClient.attachEventListeners === 'function') {
        activeClient._smartLaundryFallbackListenersBound = true;
        try {
            await activeClient.attachEventListeners();
        } catch (listenerErr) {
            console.error('[WA SyncWatch] Non-fatal attachEventListeners notice (pengiriman WA tetap aktif):', listenerErr && listenerErr.message ? listenerErr.message : listenerErr);
        }
    }

    await onClientReady(activeClient);
    return true;
}

async function recoverReadyState(activeClient, sourceLabel = 'sync-watch') {
    if (!activeClient || client !== activeClient || isDestroying || isHandlingSessionExpiry) {
        return false;
    }
    if (isReady) {
        stopReadySyncWatcher();
        return true;
    }
    if (readyRecoveryInFlight) {
        return false;
    }
    readyRecoveryInFlight = true;
    try {
        const probe = await probeClientReadiness(activeClient);
        const initAgeMs = lastInitAttemptAt > 0 ? Math.max(0, Date.now() - lastInitAttemptAt) : 0;
        const action = classifyReadinessProbe({
            ...probe,
            isReady,
            isInitializing,
            initAgeMs,
        });

        if (action === 'already_ready') {
            stopReadySyncWatcher();
            return true;
        }
        if (action === 'dead') {
            stopReadySyncWatcher();
            return false;
        }

        if (action === 'qr_visible') {
            if (isInitializing) {
                isInitializing = false;
            }
            if (!currentQR && probe.qrDataUrl) {
                currentQRDataUrl = probe.qrDataUrl;
            }
            if (waState !== 'qr_ready') {
                waState = 'qr_ready';
                lastInitError = null;
            }
            return false;
        }

        if (action === 'init_stuck') {
            console.log(`[WA SyncWatch] Inisialisasi melewati batas waktu (${Math.round(initAgeMs / 1000)}s) tanpa ready/QR (${sourceLabel}). Membuka kunci isInitializing agar bisa dipulihkan.`);
            isInitializing = false;
            return false;
        }

        if (action === 'reinject') {
            console.log(`[WA SyncWatch] WA Web sudah login (${probe.socketState}, paneSide=${probe.hasPaneSide}) tetapi inject() belum terpasang (${sourceLabel}). Menjalankan re-inject...`);
            try {
                await activeClient.inject();
                attachPostLoginFrameHandler(activeClient);
                await attachPageUiHooks(activeClient);
            } catch (reinjectErr) {
                console.error('[WA SyncWatch] Re-inject notice:', reinjectErr && reinjectErr.message ? reinjectErr.message : reinjectErr);
                return false;
            }
            // Re-probe right after inject to immediately trigger missed hasSynced if needed
            const postProbe = await probeClientReadiness(activeClient);
            if (!postProbe.alive) return false;
            if (postProbe.hasWWebJS) {
                return await fallbackPromoteWWebJSReady(activeClient);
            }
            if (postProbe.hasOnSyncedFn && (postProbe.hasSynced || postProbe.hasPaneSide)) {
                try {
                    await activeClient.pupPage.evaluate(async () => {
                        if (typeof window.onAppStateHasSyncedEvent === 'function') {
                            await window.onAppStateHasSyncedEvent();
                        }
                    });
                } catch (syncErr) {
                    console.error('[WA SyncWatch] onAppStateHasSyncedEvent after reinject threw:', syncErr && syncErr.message ? syncErr.message : syncErr);
                }
                await new Promise((r) => setTimeout(r, 300));
                if (isReady) return true;
                return await fallbackPromoteWWebJSReady(activeClient);
            }
            return isReady;
        }

        if (action === 'trigger_has_synced') {
            readySyncTriggerAttempts++;
            console.log(`[WA SyncWatch] Terdeteksi WA Web sudah tersinkronisasi (hasSynced=${probe.hasSynced}, state=${probe.socketState}, paneSide=${probe.hasPaneSide}, attempt=${readySyncTriggerAttempts}, via=${sourceLabel}). Memicu sinkronisasi ready...`);
            try {
                await activeClient.pupPage.evaluate(async () => {
                    if (typeof window.onAppStateHasSyncedEvent === 'function') {
                        await window.onAppStateHasSyncedEvent();
                    }
                });
            } catch (syncErr) {
                console.error('[WA SyncWatch] onAppStateHasSyncedEvent error (menjalankan fallback promote):', syncErr && syncErr.message ? syncErr.message : syncErr);
            }
            await new Promise((r) => setTimeout(r, 300));
            if (isReady) {
                return true;
            }
            return await fallbackPromoteWWebJSReady(activeClient);
        }

        if (action === 'trigger_ready_direct') {
            console.log(`[WA SyncWatch] window.WWebJS sudah aktif & WA Web terhubung (${sourceLabel}). Menyelesaikan status ready...`);
            return await fallbackPromoteWWebJSReady(activeClient);
        }

        return false;
    } finally {
        readyRecoveryInFlight = false;
    }
}

function startReadySyncWatcher(activeClient) {
    stopReadySyncWatcher();
    if (!activeClient || !activeClient.pupPage) return;
    const poll = async () => {
        if (readySyncWatchBusy) return;
        if (client !== activeClient || isReady || isDestroying || isHandlingSessionExpiry) {
            stopReadySyncWatcher();
            return;
        }
        if (!activeClient.pupBrowser || !activeClient.pupBrowser.isConnected() || !activeClient.pupPage || activeClient.pupPage.isClosed()) {
            stopReadySyncWatcher();
            return;
        }
        readySyncWatchBusy = true;
        try {
            await recoverReadyState(activeClient, 'sync-watch');
        } finally {
            readySyncWatchBusy = false;
        }
    };
    poll();
    readySyncWatchTimer = setInterval(poll, 2000);
}

async function attachPageUiHooks(activeClient) {
    if (!activeClient || !activeClient.pupPage || activeClient.pupPage.isClosed()) {
        return;
    }
    const page = activeClient.pupPage;
    if (activeClient._smartLaundryUiHooksPage === page) {
        return;
    }
    activeClient._smartLaundryUiHooksPage = page;

    try {
        await page.exposeFunction('onNodeWindowCloseRequested', () => {
            console.log('[WA GUI] Close / hide button clicked. Hiding window to background...');
            hideWhatsAppWindow();
        });
    } catch (_) {}

    try {
        await page.exposeFunction('onNodeLogoutRequested', async () => {
            console.log('[WA GUI] In-page logout requested. Purging session...');
            await executeLogout();
        });
    } catch (_) {}

    page.on('dialog', async (dialog) => {
        if (dialog.type() === 'beforeunload') {
            try {
                await dialog.dismiss();
            } catch (_) {}
            await hideWhatsAppWindow();
        }
    });

    const installUiScript = () => {
        if (!window.__smartLaundryBeforeUnloadBound) {
            window.__smartLaundryBeforeUnloadBound = true;
            window.addEventListener('beforeunload', (e) => {
                try {
                    if (window.onNodeWindowCloseRequested) {
                        window.onNodeWindowCloseRequested();
                    }
                } catch (_) {}
                e.preventDefault();
                e.returnValue = '';
                return '';
            });
        }

        const injectHideBar = () => {
            if (document.getElementById('smart-laundry-hide-bar') || !document.body) return;
            const bar = document.createElement('div');
            bar.id = 'smart-laundry-hide-bar';
            bar.style.cssText = 'position:fixed;top:0;left:0;right:0;height:38px;background:linear-gradient(90deg,#0f766e,#0d9488);color:white;display:flex;align-items:center;justify-content:space-between;padding:0 16px;font-family:Segoe UI,Helvetica,Arial,sans-serif;font-size:13px;font-weight:500;z-index:9999999;box-shadow:0 2px 8px rgba(0,0,0,0.25);';
            bar.innerHTML = '<div style="display:flex;align-items:center;gap:8px;"><span style="font-size:16px;">🧺</span><span><b>Smart Laundry</b> — <span style="opacity:0.9;">Layanan WhatsApp Aktif</span></span></div><div style="display:flex;align-items:center;gap:8px;"><button id="smart-laundry-logout-btn" style="background:rgba(239,68,68,0.25);border:1px solid rgba(239,68,68,0.6);color:white;padding:4px 12px;border-radius:6px;font-size:12px;font-weight:600;cursor:pointer;display:flex;align-items:center;gap:4px;transition:background 0.2s;"><span>🚪</span> Logout</button><button id="smart-laundry-hide-btn" style="background:rgba(255,255,255,0.2);border:1px solid rgba(255,255,255,0.4);color:white;padding:4px 14px;border-radius:6px;font-size:12px;font-weight:600;cursor:pointer;display:flex;align-items:center;gap:6px;transition:background 0.2s;"><span>✕</span> Tutup / Sembunyikan</button></div>';
            document.body.prepend(bar);
            document.body.style.paddingTop = '38px';

            const hideBtn = document.getElementById('smart-laundry-hide-btn');
            if (hideBtn) {
                hideBtn.onmouseover = () => { hideBtn.style.background = 'rgba(255,255,255,0.35)'; };
                hideBtn.onmouseout = () => { hideBtn.style.background = 'rgba(255,255,255,0.2)'; };
                hideBtn.addEventListener('click', (e) => {
                    e.preventDefault();
                    e.stopPropagation();
                    if (window.onNodeWindowCloseRequested) {
                        window.onNodeWindowCloseRequested();
                    }
                });
            }

            const logoutBtn = document.getElementById('smart-laundry-logout-btn');
            if (logoutBtn) {
                logoutBtn.onmouseover = () => { logoutBtn.style.background = 'rgba(239,68,68,0.85)'; };
                logoutBtn.onmouseout = () => { logoutBtn.style.background = 'rgba(239,68,68,0.25)'; };
                logoutBtn.addEventListener('click', (e) => {
                    e.preventDefault();
                    e.stopPropagation();
                    if (confirm('Apakah Anda yakin ingin mengeluarkan akun WhatsApp ini dari sistem?')) {
                        if (window.onNodeLogoutRequested) {
                            window.onNodeLogoutRequested();
                        }
                    }
                });
            }
        };

        if (!window.__smartLaundryHideBarTimer) {
            window.__smartLaundryHideBarTimer = setInterval(injectHideBar, 2000);
        }
        if (document.readyState === 'loading') {
            window.addEventListener('DOMContentLoaded', injectHideBar, { once: true });
        } else {
            injectHideBar();
        }
    };

    try {
        await page.evaluateOnNewDocument(installUiScript);
    } catch (_) {}
    try {
        await page.evaluate(installUiScript);
    } catch (_) {}

    page.on('console', msg => {
        const text = msg.text();
        if (text.includes('Haste-supplied') || text.includes('fburl.com') || text.includes('QPL event')) {
            return;
        }
        if (text.includes('error') || text.includes('failed') || text.includes('Poll') || text.includes('WWebJS')) {
            console.log('[Puppeteer Console]', text);
        }
    });
}

async function probeLoginPage(activeClient) {
    if (!activeClient || !activeClient.pupPage || activeClient.pupPage.isClosed()) {
        return { alive: false, url: '', hasSocket: false, qrDataUrl: null };
    }
    try {
        const res = await activeClient.pupPage.evaluate(() => {
            let hasSocket = false;
            try {
                const m = window.require && window.require('WAWebSocketModel');
                hasSocket = Boolean(m && m.Socket);
            } catch (_) {}
            let qrDataUrl = null;
            if (!hasSocket) {
                const canvases = Array.from(document.querySelectorAll('canvas'));
                const best = canvases.find((c) => c.width >= 100 && c.height >= 100) || null;
                if (best) {
                    try { qrDataUrl = best.toDataURL('image/png'); } catch (_) {}
                }
            }
            return { url: location.href || '', hasSocket, qrDataUrl };
        });
        return { alive: true, ...res };
    } catch (_) {
        return { alive: false, url: '', hasSocket: false, qrDataUrl: null };
    }
}

function attachPostLoginFrameHandler(activeClient) {
    if (!activeClient || !activeClient.pupPage || activeClient._smartLaundryFrameBound) {
        return;
    }
    activeClient._smartLaundryFrameBound = true;
    activeClient.pupPage.on('framenavigated', async (frame) => {
        try {
            if (frame !== activeClient.pupPage.mainFrame()) return;
            const url = frame.url() || '';
            if (url.includes('post_logout=1') || activeClient.lastLoggedOut) {
                activeClient.emit('disconnected', 'LOGOUT');
                activeClient.lastLoggedOut = false;
                return;
            }
            if (!url.includes('/login')) {
                await activeClient.inject();
            }
        } catch (err) {
            console.log('[WA LoginWatch] Re-inject after navigation notice:', err && err.message ? err.message : err);
        }
    });
}

function startLoginPageWatcher(activeClient) {
    stopLoginPageWatcher();
    if (!activeClient || !activeClient.pupPage) return;
    console.log('[WA LoginWatch] Menjaga jendela QR /login/ tetap terbuka sambil menunggu scan & login...');
    const poll = async () => {
        if (loginPageWatchBusy) return;
        if (client !== activeClient || isReady || isDestroying || isHandlingSessionExpiry) {
            stopLoginPageWatcher();
            return;
        }
        if (!activeClient.pupBrowser || !activeClient.pupBrowser.isConnected() || !activeClient.pupPage || activeClient.pupPage.isClosed()) {
            stopLoginPageWatcher();
            return;
        }
        loginPageWatchBusy = true;
        try {
            const probe = await probeLoginPage(activeClient);
            if (!probe.alive) {
                return;
            }
            if (!probe.hasSocket) {
                if (probe.qrDataUrl) {
                    currentQR = null;
                    currentQRDataUrl = probe.qrDataUrl;
                    waState = 'qr_ready';
                    lastInitError = null;
                } else {
                    waState = 'needs_relogin';
                }
                return;
            }
            // User completed login on /login/ and WA loaded WAWebSocketModel.Socket!
            console.log(`[WA LoginWatch] Login terdeteksi (${probe.url})! Menghubungkan whatsapp-web.js...`);
            currentQRDataUrl = null;
            waState = 'initializing';
            lastInitError = null;
            needsRelogin = false;
            try {
                await activeClient.inject();
                attachPostLoginFrameHandler(activeClient);
                await attachPageUiHooks(activeClient);
                stopLoginPageWatcher();
                startReadySyncWatcher(activeClient);
            } catch (injectErr) {
                loginInjectRetries++;
                const emsg = injectErr && injectErr.message ? injectErr.message : String(injectErr);
                console.error(`[WA LoginWatch] Inject retry ${loginInjectRetries}/5 failed: ${emsg}`);
                if (loginInjectRetries >= 5) {
                    stopLoginPageWatcher();
                    lastInitError = emsg;
                    waState = 'error';
                    needsRelogin = true;
                }
            }
        } finally {
            loginPageWatchBusy = false;
        }
    };
    poll();
    loginPageWatchTimer = setInterval(poll, 2000);
}

function attachBrowserDisconnectHandler(activeClient) {
    if (!activeClient || !activeClient.pupBrowser || activeClient._smartLaundryDisconnectBound) {
        return;
    }
    activeClient._smartLaundryDisconnectBound = true;
    activeClient.pupBrowser.on('disconnected', () => {
        if (client !== activeClient && !isIntentionalDestroy) {
            return;
        }
        stopLoginPageWatcher();
        stopReadySyncWatcher();
        console.log('[WA] Chromium browser process disconnected / closed.');
        isReady = false;
        isInitializing = false;
        clientInfo = null;
        currentQR = null;
        currentQRDataUrl = null;
        cdpSession = null;
        cdpWindowId = null;
        currentClientHasUnlimitedQr = false;

        if (!shouldAutoReconnectTransient({
            isIntentionalDestroy,
            isDestroying,
            needsRelogin: needsRelogin || isHandlingSessionExpiry,
            hasSavedSession: hasSavedSession(),
            reconnectFailures,
        })) {
            if (!isIntentionalDestroy && !isDestroying && !needsRelogin) {
                waState = hasSavedSession() ? 'error' : 'needs_relogin';
                if (!hasSavedSession()) needsRelogin = true;
            }
            console.log('[WA] Skip browser auto-reconnect (intentional/needs_relogin/max retries reached).');
            return;
        }

        reconnectFailures++;
        const delayMs = computeReconnectDelayMs(reconnectFailures);
        if (!reconnectTimer) {
            console.log(`[WA] Re-launching Chromium in background in ${delayMs / 1000}s (attempt ${reconnectFailures}/2)...`);
            reconnectTimer = setTimeout(() => {
                reconnectTimer = null;
                if (!isReady && !isInitializing && !needsRelogin && hasSavedSession()) {
                    initializeClient({ showWindow: false });
                }
            }, delayMs);
        }
    });
}

async function waitForCleanupIdle(maxWaitMs = 10000) {
    const start = Date.now();
    while ((isDestroying || isHandlingSessionExpiry) && (Date.now() - start) < maxWaitMs) {
        await new Promise((r) => setTimeout(r, 200));
    }
}

async function initializeClient(options = {}) {
    if (options.showWindow !== undefined) {
        shouldShowWindowOnReady = Boolean(options.showWindow);
    }
    const isUserOpen = Boolean(options.showWindow ?? shouldShowWindowOnReady);
    const allowUnlimitedQr = Boolean(options.allowUnlimitedQr ?? isUserOpen);

    if (options.force && !options.isCleanRetry) {
        await waitForCleanupIdle(10000);
        didCleanRetryForOpenGui = false;
    }

    const shouldPreCleanSession = Boolean(
        options.force &&
        !options.isCleanRetry &&
        isUserOpen &&
        shouldCleanSessionBeforeUserOpen({
            needsRelogin,
            hasSavedSession: hasSavedSession(),
            lastInitError,
            lastDisconnectReason,
        })
    );

    if (options.force) {
        needsRelogin = false;
        lastDisconnectReason = null;
        lastInitError = null;
        reconnectFailures = 0;
    }
    if (needsRelogin && !options.force) {
        console.log('[WA] Skip auto-initialization: session requires manual relogin (click "Buka WhatsApp Web").');
        return;
    }
    if (isInitializing || isDestroying || isHandlingSessionExpiry) {
        console.log(`[WA] Skip initialization (isInitializing=${isInitializing}, isDestroying=${isDestroying}, isHandlingSessionExpiry=${isHandlingSessionExpiry})`);
        return;
    }

    if (isReady && client && client.pupBrowser && client.pupBrowser.isConnected()) {
        console.log('[WA] WhatsApp client is already active and connected. Showing window...');
        await showWhatsAppWindow();
        return;
    }

    // Cancel any pending reconnect timer
    if (reconnectTimer) {
        clearTimeout(reconnectTimer);
        reconnectTimer = null;
    }

    isInitializing = true;
    waState = 'initializing';
    lastInitAttemptAt = Date.now();
    currentQR = null;
    console.log(`[WA] Initializing WhatsApp client (showWindow=${shouldShowWindowOnReady}, force=${Boolean(options.force)}, allowUnlimitedQr=${allowUnlimitedQr}, preClean=${shouldPreCleanSession})...`);

    // Destroy dead client if exists safely without triggering auto-reconnect cascade
    if (client) {
        await destroyClientSafely(false);
    }

    // If previous attempt already proved the session is expired/corrupt (e.g. reading 'Socket'),
    // purge stale session files BEFORE launching Chrome so user lands directly on fresh QR.
    if (shouldPreCleanSession) {
        console.log('[WA] Clearing broken/expired session before opening fresh QR window...');
        isDestroying = true;
        try {
            await clearSessionData();
        } finally {
            isDestroying = false;
        }
    }

    // Ensure no orphaned Chrome/Edge process from an abrupt exit still holds wa_auth\session lock
    await cleanupOrphanedSessionBrowsers(path.join(AUTH_DATA_PATH, 'session'));

    client = createNewClient({ allowUnlimitedQr });
    const activeClient = client;

    try {
        await activeClient.initialize();

        // Hook Chromium process disconnect / exit
        attachBrowserDisconnectHandler(activeClient);

        if (client === activeClient && activeClient.pupPage) {
            await attachPageUiHooks(activeClient);

            // If initialized in background, hide window as soon as page loads
            if (!shouldShowWindowOnReady) {
                setTimeout(hideWhatsAppWindow, 1000);
            }
        }

        // Proactively watch for already-synced WA Web sessions (fixes whatsapp-web.js change:hasSynced race)
        startReadySyncWatcher(activeClient);
    } catch (err) {
        const msg = err && err.message ? err.message : String(err);
        // Re-read live global flag in case user clicked WA while a background startup init was in flight
        const effectiveUserOpen = Boolean(isUserOpen || shouldShowWindowOnReady);
        console.error(`[WA] Initialization error (effectiveUserOpen=${effectiveUserOpen}):`, msg);
        isInitializing = false;
        isReady = false;
        lastInitError = msg;

        const browserConnected = Boolean(activeClient && activeClient.pupBrowser && activeClient.pupBrowser.isConnected());

        // WhatsApp Web A/B routes logged-out sessions to https://web.whatsapp.com/login/
        // where WAWebSocketModel is null until the user scans the QR canvas.
        // If the user opened WA, keep THAT window open and watch until login finishes!
        if (effectiveUserOpen && browserConnected && !isNetworkInitError(msg)) {
            const probe = await probeLoginPage(activeClient);
            const onLoginRoute = probe.url.includes('/login') || Boolean(probe.qrDataUrl);
            if (onLoginRoute) {
                console.log(`[WA] Detected live WA /login/ screen (${probe.url}, hasCanvas=${Boolean(probe.qrDataUrl)}). Keeping QR window open until login!`);
                markAuthenticated(false);
                attachBrowserDisconnectHandler(activeClient);
                needsRelogin = true;
                currentQR = null;
                currentQRDataUrl = probe.qrDataUrl || null;
                waState = probe.qrDataUrl ? 'qr_ready' : 'needs_relogin';
                lastDisconnectReason = 'LOGIN_PAGE_WAITING_SCAN';
                lastInitError = null;
                startLoginPageWatcher(activeClient);
                await showWhatsAppWindow();
                return;
            }
        }

        // If the user explicitly clicked WA and a broken/stale session failed (e.g. reading 'Socket'),
        // purge the broken session ONCE and immediately reopen a fresh QR window waiting for login.
        if (shouldRetryCleanQrOnUserOpen({
            isUserOpen: effectiveUserOpen,
            hasRetriedClean: didCleanRetryForOpenGui,
            errOrReason: msg,
        })) {
            console.log(`[WA] User-open recovery: clearing broken session after "${msg}" and reopening fresh QR window...`);
            didCleanRetryForOpenGui = true;
            isDestroying = true;
            try {
                await destroyClientSafely(false);
                await clearSessionData();
            } finally {
                isDestroying = false;
            }
            return initializeClient({
                showWindow: true,
                force: true,
                allowUnlimitedQr: true,
                isCleanRetry: true,
            });
        }

        if (!shouldAutoCloseOnInitError({ isUserOpen: effectiveUserOpen, err: msg, browserConnected })) {
            console.log('[WA] Keeping WhatsApp Web window open (user-opened fallback) so user can inspect/login instead of auto-closing.');
            attachBrowserDisconnectHandler(activeClient);
            needsRelogin = true;
            waState = 'error';
            lastDisconnectReason = lastDisconnectReason || 'INIT_INJECT_FAILED';
            startLoginPageWatcher(activeClient);
            await showWhatsAppWindow();
            return;
        }

        await destroyClientSafely(false);
        if (isFatalSessionReason(msg) || isBrokenSessionInitError(msg) || (!hasSavedSession() && !options.force)) {
            markAuthenticated(false);
            needsRelogin = true;
            waState = 'needs_relogin';
            lastDisconnectReason = lastDisconnectReason || 'SESSION_EXPIRED';
        } else if (!needsRelogin) {
            waState = 'error';
            if (!isNetworkInitError(msg)) {
                reconnectFailures++;
            }
        }
    }
}

function onQrReceived(qr) {
    // If authenticated.flag existed, the saved session expired on the phone/server side -> clear flag so watchdogs won't loop
    if (hasSavedSession()) {
        console.log('[WA] Saved session is no longer valid (WhatsApp requested QR). Clearing stale auth flag.');
        markAuthenticated(false);
        lastDisconnectReason = 'SESSION_EXPIRED';
    }
    stopLoginPageWatcher();
    currentQR = qr;
    currentQRDataUrl = null;
    isInitializing = false;
    isReady = false;
    lastInitError = null;
    waState = 'qr_ready';
    console.log('[WA] New QR code generated. Siap dipindai dari layar Pengaturan maupun jendela Web.');
    if (shouldShowWindowOnReady) {
        showWhatsAppWindow();
    }
    if (!readySyncWatchTimer && client && client.pupPage) {
        startReadySyncWatcher(client);
    }
}

async function applyIdbPatch(page) {
    if (!page) return;
    try {
        await page.evaluate(() => {
            if (window._idbUndefinedKeyPatchApplied) return;
            window._idbUndefinedKeyPatchApplied = true;

            const origGet = IDBObjectStore.prototype.get;
            IDBObjectStore.prototype.get = function patchedGet(key) {
                if (key === undefined || key === null || key === '') {
                    // Use a sentinel key guaranteed to not exist — avoids the DataError
                    return origGet.call(this, '\u0000__NEVER_MATCH_SENTINEL__\u0000');
                }
                return origGet.call(this, key);
            };
            console.log('[IDBPatch] IDBObjectStore.get patched — undefined key → sentinel (never-match)');
        });
        console.log('[IDBPatch] Browser IDB patch applied successfully');
    } catch (patchErr) {
        console.error('[IDBPatch] Failed to apply IDB patch:', patchErr.message);
    }
}

async function onClientReady(expectedClient = null) {
    if (expectedClient && client !== expectedClient) {
        return;
    }
    if (isReady) {
        stopLoginPageWatcher();
        stopReadySyncWatcher();
        return;
    }
    stopLoginPageWatcher();
    stopReadySyncWatcher();
    isReady = true;
    isInitializing = false;
    needsRelogin = false;
    didCleanRetryForOpenGui = false;
    waState = 'ready';
    lastDisconnectReason = null;
    lastInitError = null;
    reconnectFailures = 0;
    currentQR = null;
    currentQRDataUrl = null;
    clientInfo = client ? client.info : null;
    serviceStartTime = Math.floor(Date.now() / 1000);
    markAuthenticated(true);
    const phoneNumber = clientInfo?.wid?.user || 'unknown';
    console.log('\n========================================');
    console.log('  ✅ WHATSAPP CONNECTED!');
    console.log(`  📱 Nomor: ${phoneNumber}`);
    console.log('========================================\n');

    if (client && client.pupPage) {
        await attachPageUiHooks(client);
    }

    if (shouldShowWindowOnReady) {
        await showWhatsAppWindow();
    } else {
        await hideWhatsAppWindow();
    }

    if (client && client.pupPage) {
        await applyIdbPatch(client.pupPage);
    }
}

// Helper to send the welcome poll dynamically
async function sendWelcomePoll(chatId, sender, config) {
    openChatWindowSafely(chatId);
    try {
        const menu = config.chatbot_menu || [];
        const options = menu.map(item => item.label);
        
        if (options.length === 0) {
            console.log('[Chatbot] Menu is empty. Welcome poll not sent.');
            return;
        }

        const storeName = config.biz_name || config.store_name || 'Smart Laundry';
        const welcomeTitle = config.chatbot_welcome_message || `Halo! Selamat datang di ${storeName}. 😊 Ada yang bisa kami bantu?`;
        const welcomePoll = new Poll(
            welcomeTitle,
            options,
            { allowMultipleAnswers: false }
        );
        const createdAt = Date.now();
        const sentMsg = await sendBotMessage(chatId, welcomePoll);
        const msgId = sentMsg?.id?.id;
        const pollId = sentMsg?.id?._serialized || (msgId ? `true_${chatId}_${msgId}` : null);

        // Always register for monitoring — even if sentMsg is undefined (e.g. @lid contacts)
        // Use pollId as key when available, otherwise fall back to sender-based key
        const monitorKey = pollId || `sender:${sender}:${createdAt}`;
        activePollsToMonitor.set(monitorKey, {
            chatId: chatId,
            sender: sender,
            config: config,
            pollId: pollId,  // null for @lid contacts where sentMsg returns undefined
            createdAt: createdAt
        });
        
        // Reset user state to root
        const identities = await resolveIdentities(chatId);
        const state = {
            menuPath: [],
            lastPollId: pollId || null,
            lastPollTime: createdAt,
            currentOptions: menu.map((item, idx) => ({ index: idx, label: item.label, item: item }))
        };
        saveUserState(identities, state);
        console.log(`[Chatbot] Welcome Poll sent to ${sender}. monitorKey="${monitorKey}" pollId=${pollId}. Monitoring active.`);
    } catch (e) {
        console.error('[Chatbot] Error sending welcome poll:', e.message);
    }
}

// Helper to send text or api response as a poll if short enough, or text + separate poll if long
async function sendResponseAsPoll(chatId, sender, text, customOptions, config) {
    openChatWindowSafely(chatId);
    const cleanText = text || 'Informasi tidak tersedia.';
    const options = customOptions || ['🔙 Kembali ke Menu Utama', '📞 Hubungi Staff (Kasir)'];
    
    const mappedOptions = options.map((label, idx) => {
        let item = { type: 'back' };
        if (label.includes('Hubungi Staff') || label.includes('Kasir')) {
            item = { type: 'staff' };
        } else if (label.includes('tidak menemukan') || label.includes('cucian saya')) {
            item = { type: 'api', action: 'status_by_nota' };
        } else if (label.includes('Kembali')) {
            item = { type: 'back' };
        }
        return { index: idx, label: label, item: item };
    });

    if (cleanText.length <= 255) {
        try {
            const poll = new Poll(cleanText, options, { allowMultipleAnswers: false });
            const sentMsg = await sendBotMessage(chatId, poll);
            const msgId = sentMsg?.id?.id;
            const pollId = sentMsg?.id?._serialized || (msgId ? `true_${chatId}_${msgId}` : null);
            if (pollId) {
                activePollsToMonitor.set(pollId, {
                    chatId: chatId,
                    sender: sender,
                    config: config,
                    createdAt: Date.now()
                });
            }
            
            // Set user state to root with the new poll ID
            const identities = await resolveIdentities(chatId);
            const state = {
                menuPath: [],
                lastPollId: pollId || null,
                lastPollTime: Date.now(),
                currentOptions: mappedOptions
            };
            saveUserState(identities, state);
            console.log(`[Chatbot] Sent response as single poll to ${sender}.`);
            return;
        } catch (e) {
            console.error('[Chatbot] Failed to send response as poll, falling back to text:', e.message);
        }
    }
    
    // Fallback if text is > 255 characters
    try {
        await sendBotMessage(chatId, cleanText);
        
        const backPoll = new Poll(
            'Pilih opsi di bawah untuk navigasi:',
            options,
            { allowMultipleAnswers: false }
        );
        const _backCreatedAt = Date.now();
        const sentMsg = await sendBotMessage(chatId, backPoll);
        const msgId = sentMsg?.id?.id;
        const pollId = sentMsg?.id?._serialized || (msgId ? `true_${chatId}_${msgId}` : null);
        const _backKey = pollId || `sender:${sender}:${_backCreatedAt}`;
        activePollsToMonitor.set(_backKey, {
            chatId: chatId, sender: sender, config: config,
            pollId: pollId, createdAt: _backCreatedAt
        });
        const identities = await resolveIdentities(chatId);
        const state = {
            menuPath: [],
            lastPollId: pollId || null,
            lastPollTime: Date.now(),
            currentOptions: mappedOptions
        };
        saveUserState(identities, state);
        console.log(`[Chatbot] Sent response as text + back poll to ${sender}.`);
    } catch (e) {
        console.error('[Chatbot] Error sending fallback response:', e.message);
    }
}

// Helper to execute a menu item action
async function executeMenuItem(chatId, sender, selectedItem, choiceIndex, config, pollId = null) {
    const identities = await resolveIdentities(chatId);
    const state = getUserState(identities) || { menuPath: [] };
    
    if (selectedItem.type === 'text') {
        const responseText = selectedItem.response || 'Informasi tidak tersedia.';
        await sendResponseAsPoll(chatId, sender, responseText, null, config);
    } 
    else if (selectedItem.type === 'api') {
        if (selectedItem.action === 'status_cucian') {
            fetchStatusCucian(sender, 'laundry', async (err, replyText) => {
                let responseText = replyText;
                if (err) {
                    console.error('[Chatbot] Error checking laundry status:', err.message);
                    responseText = 'Maaf, terjadi kesalahan saat mengecek status cucian Anda.';
                } else if (!replyText) {
                    responseText = 'Maaf, status cucian tidak dapat ditemukan saat ini.';
                }
                const customOpts = ['🔍 Saya tidak menemukan cucian saya', '🔙 Kembali ke Menu Utama', '📞 Hubungi Staff (Kasir)'];
                await sendResponseAsPoll(chatId, sender, responseText, customOpts, config);
            });
        } else if (selectedItem.action === 'status_setrika') {
            fetchStatusCucian(sender, 'gosok', async (err, replyText) => {
                let responseText = replyText;
                if (err) {
                    console.error('[Chatbot] Error checking setrika status:', err.message);
                    responseText = 'Maaf, terjadi kesalahan saat mengecek status setrika Anda.';
                } else if (!replyText) {
                    responseText = 'Maaf, status setrika tidak dapat ditemukan saat ini.';
                }
                const customOpts = ['🔍 Saya tidak menemukan cucian saya', '🔙 Kembali ke Menu Utama', '📞 Hubungi Staff (Kasir)'];
                await sendResponseAsPoll(chatId, sender, responseText, customOpts, config);
            });
        } else if (selectedItem.action === 'status_by_nota') {
            userMenuState.set(sender, {
                menuPath: state.menuPath,
                lastPollId: pollId,
                lastPollTime: Date.now(),
                currentOptions: state.currentOptions,
                waitingForOrderId: true
            });
            await sendBotMessage(chatId, 'Silakan ketik nomor nota Kakak secara langsung (contoh: *123*) untuk melacak status pesanan tersebut.\n\n*(Catatan: Nomor nota dapat dilihat di bagian paling atas kertas nota fisik Kakak, di sebelah tulisan *Order: #* atau *Nota #*)*');
        } else {
            await sendResponseAsPoll(chatId, sender, 'Fitur otomatis ini belum tersedia.', null, config);
        }
    } 
    else if (selectedItem.type === 'staff') {
        const responseText = selectedItem.response || 'Hubungi kasir kami.';
        await sendBotMessage(chatId, responseText);
        
        staffChatCooldown.set(sender, Date.now());
        console.log(`[Chatbot] Customer ${sender} requested staff. Chatbot paused.`);

        try {
            const chat = await client.getChatById(chatId);
            await chat.markUnread();
            console.log(`[Chatbot] Marked chat ${sender} as unread for the admin.`);
        } catch (e) {
            console.error('[Chatbot] Error marking unread:', e.message);
        }
    } 
    else if (selectedItem.type === 'poll') {
        try {
            const options = (selectedItem.children || []).map(child => child.label);
            options.push('🔙 Kembali ke Menu Utama');

            const subPollTitle = selectedItem.poll_title || selectedItem.label || 'Pilih opsi:';
            const subPoll = new Poll(
                subPollTitle,
                options,
                { allowMultipleAnswers: false }
            );
            const _subCreatedAt = Date.now();
            const sentMsg = await sendBotMessage(chatId, subPoll);
            const msgId = sentMsg?.id?.id;
            const pollId = sentMsg?.id?._serialized || (msgId ? `true_${chatId}_${msgId}` : null);
            const _subKey = pollId || `sender:${sender}:${_subCreatedAt}`;
            if (true) {
                activePollsToMonitor.set(_subKey, {
                    chatId: chatId,
                    sender: sender,
                    config: config,
                    createdAt: Date.now()
                });
            }
            
            const mappedOptions = (selectedItem.children || []).map((child, idx) => ({ index: idx, label: child.label, item: child }));
            mappedOptions.push({ index: (selectedItem.children || []).length, label: '🔙 Kembali ke Menu Utama', item: { type: 'back' } });

            const identities = await resolveIdentities(chatId);
            const state = {
                menuPath: [choiceIndex],
                lastPollId: pollId || null,
                lastPollTime: Date.now(),
                currentOptions: mappedOptions
            };
            saveUserState(identities, state);
            console.log(`[Chatbot] Sent sub-poll to ${sender}. Path updated to [${choiceIndex}]`);
        } catch (e) {
            console.error('[Chatbot] Error sending sub-poll:', e.message);
        }
    } 
    else if (selectedItem.type === 'back') {
        await sendWelcomePoll(chatId, sender, config);
    }
}

// Helper to process vote selection (shared by event listener and manual polling)
async function handleVoteSelection(chatId, sender, choice, choiceIndex, config, pollId) {
    const choiceStr = typeof choice === 'string' ? choice : (choice?.name || choice?.title || (typeof choice === 'object' ? JSON.stringify(choice) : String(choice || '')));

    // Check if staff is chatting with this user (cooldown from config, default 30 min)
    const lastStaffChat = staffChatCooldown.get(sender) || 0;
    const staffCooldownMs = (config.chatbot_staff_cooldown !== undefined ? config.chatbot_staff_cooldown : 30) * 60 * 1000;
    if (Date.now() - lastStaffChat < staffCooldownMs) {
        console.log(`[Chatbot] Skipping vote reply for ${sender} karena auto-reply sedang di-pause (staff manual message terdeteksi dalam 30 menit terakhir).`);
        return;
    }

    // Get or initialize user state
    const identities = await resolveIdentities(chatId);
    let state = getUserState(identities);
    if (!state) {
        state = { menuPath: [], lastPollId: pollId, lastPollTime: Date.now() };
        saveUserState(identities, state);
    }

    // Resolve menu structure
    const menu = config.chatbot_menu || [];
    let selectedItem = null;

    // If the user selects any back option, always return to main menu
    if (choiceStr.includes('Kembali') || choiceStr.includes('kembali')) {
        selectedItem = { type: 'back' };
    } else if (choiceStr.includes('tidak menemukan') || choiceStr.includes('cucian saya')) {
        selectedItem = { type: 'api', action: 'status_by_nota' };
    } else if (choiceStr.includes('Hubungi Staff') || choiceStr.includes('Kasir') || choiceStr.includes('staff')) {
        selectedItem = menu.find(item => item.type === 'staff') || {
            type: 'staff',
            response: 'Baik Kak, pesan Anda telah kami teruskan ke staf kasir kami. Staf kami akan segera membalas chat Anda secara manual. Terima kasih! 😊'
        };
    } else if (state.menuPath.length === 0) {
        // We are at root level
        selectedItem = menu[choiceIndex];
    } else {
        // We are at sub-menu level
        const parentIdx = state.menuPath[0];
        const parentItem = menu[parentIdx];
        if (parentItem && parentItem.children) {
            if (choiceIndex === parentItem.children.length || choiceStr.includes('Kembali')) {
                selectedItem = { type: 'back' };
            } else {
                selectedItem = parentItem.children[choiceIndex];
            }
        }
    }

    if (!selectedItem) {
        console.log(`[Chatbot] Menu item not found for index ${choiceIndex} at path [${state.menuPath.join(', ')}]`);
        return;
    }

    console.log(`[Chatbot] Resolved action type: ${selectedItem.type} for customer ${sender}`);
    
    // Optionally delete the voted poll message for everyone
    if (config.chatbot_delete_polls === true && pollId) {
        try {
            client.getMessageById(pollId).then(async (msg) => {
                if (msg) {
                    await msg.delete(true);
                    console.log(`[Chatbot] Voted poll ${pollId} deleted for everyone.`);
                }
            }).catch(e => {
                console.error('[Chatbot] Failed to retrieve/delete poll message:', e.message);
            });
        } catch (e) {
            console.error('[Chatbot] Error scheduling poll deletion:', e.message);
        }
    }

    await executeMenuItem(chatId, sender, selectedItem, choiceIndex, config, pollId);
}

// Helper to manually query votes directly in browser context
// messageId: specific poll ID to filter by (null = return all votes)
// since: Unix ms timestamp — only return votes newer than this
async function getPollVotesDirectly(messageId, since) {
    if (!isReady || !client.pupPage) return [];
    try {
        const pollVotes = await client.pupPage.evaluate(async (messageId, since) => {
            try {
                const schema = window.require('WAWebPollsVotesSchema');
                const table = schema.getTable();
                const allVotes = await table.all();

                const shortMsgId = messageId ? messageId.split('_').pop() : null;

                const filtered = allVotes.filter(item => {
                    // Filter by specific poll if messageId provided
                    if (messageId) {
                        if (!item.parentMsgKey) return false;
                        try {
                            const parentKey = item.parentMsgKey._serialized ||
                                (item.parentMsgKey.toString ? item.parentMsgKey.toString() : '');
                            if (parentKey !== messageId &&
                                !(shortMsgId && shortMsgId.length > 8 && parentKey.includes(shortMsgId))) {
                                return false;
                            }
                        } catch (e) { return false; }
                    }
                    // Filter by timestamp if 'since' provided (for sender-based monitoring)
                    if (since && item.senderTimestampMs && item.senderTimestampMs <= since) return false;
                    return true;
                });

                return filtered.map((item) => {
                    const typedArray = new Uint8Array(item.selectedOptionLocalIds);
                    return {
                        voter: item.sender ? (item.sender._serialized || item.sender) : null,
                        selectedOptionLocalIds: Array.from(typedArray),
                        senderTimestampMs: item.senderTimestampMs || 0
                    };
                });
            } catch (innerErr) {
                return { error: innerErr.message };
            }
        }, messageId, since);

        if (pollVotes && pollVotes.error) {
            console.error('[PollMonitor] Browser IDB error:', pollVotes.error);
            return [];
        }
        if (pollVotes && pollVotes.length > 0) {
            console.log('[PollMonitor] Browser db returned:', JSON.stringify(pollVotes));
        }
        return pollVotes || [];
    } catch (e) {
        console.error('[PollMonitor] Puppeteer error in getPollVotesDirectly:', e.message);
        return [];
    }
}

// Counter for periodic debug logging
let _pollCheckCount = 0;

// Function to manually query votes for active polls (Workaround for unstable vote_update event)
async function checkActivePollVotes() {
    // Only check and log if WhatsApp is connected AND there are active polls waiting for customer vote
    if (!isReady || activePollsToMonitor.size === 0) return;

    const config = loadConfig();
    if (config.wa_master_enabled === false || config.chatbot_enabled === false) {
        activePollsToMonitor.clear();
        return;
    }

    _pollCheckCount++;
    if (_pollCheckCount <= 5 || _pollCheckCount % 40 === 0) {
        console.log(`[PollMonitor] ⏱ Timer #${_pollCheckCount}: isReady=${isReady} activePolls=${activePollsToMonitor.size}${activePollsToMonitor.size > 0 ? ' IDs: ' + [...activePollsToMonitor.keys()].map(k => k.split('_').pop()).join(', ') : ''}`);
    }

    const now = Date.now();
    for (const [pollId, info] of activePollsToMonitor.entries()) {
        // Expire polls after 10 minutes to avoid memory leak
        if (now - info.createdAt > 10 * 60 * 1000) {
            activePollsToMonitor.delete(pollId);
            continue;
        }

        try {
            // If info.pollId is null (e.g. @lid contacts where sentMsg returns undefined),
            // use sender+timestamp filtering instead of pollId-based IDB lookup
            const votes = info.pollId
                ? await getPollVotesDirectly(info.pollId, null)
                : await getPollVotesDirectly(null, info.createdAt);
            if (votes && votes.length > 0) {
                console.log(`[PollMonitor] Poll ${pollId} has votes: ${JSON.stringify(votes)}`);
                const cleanChatId = info.chatId.replace('@c.us', '').replace('@lid', '');
                const cleanSender = info.sender.replace('@c.us', '').replace('@lid', '');

                // FIX Bug #4: async loop to handle LID↔phone mismatch via contact lookup
                let userVote = null;
                for (const v of votes) {
                    const voter = v.voter || '';
                    const cleanVoter = voter.replace('@c.us', '').replace('@lid', '');

                    let matched = cleanVoter === cleanChatId || cleanVoter === cleanSender;

                    // If no direct string match, resolve contact to compare phone number
                    if (!matched && voter) {
                        try {
                            const voterContact = await client.getContactById(voter);
                            if (voterContact && voterContact.number) {
                                const resolvedPhone = voterContact.number;
                                matched = resolvedPhone === cleanSender || resolvedPhone === cleanChatId;
                                if (matched) {
                                    console.log(`[PollMonitor] Voter resolved via contact lookup: ${cleanVoter} → ${resolvedPhone}`);
                                }
                            }
                        } catch (e) { /* ignore lookup errors */ }
                    }

                    console.log(`[PollMonitor] Voter check: cleanVoter="${cleanVoter}", cleanSender="${cleanSender}". Matched: ${matched}`);
                    if (matched) {
                        userVote = v;
                        break;
                    }
                }

                if (userVote && userVote.selectedOptionLocalIds && userVote.selectedOptionLocalIds.length > 0) {
                    const choiceIndex = userVote.selectedOptionLocalIds[0];

                    const identities = await resolveIdentities(info.sender);
                    const state = getUserState(identities);
                    const matchedOpt = state && state.currentOptions ? state.currentOptions[choiceIndex] : null;
                    const choice = matchedOpt ? matchedOpt.label : `Option ${choiceIndex + 1}`;

                    console.log(`[PollMonitor] Detected matching vote on poll ${pollId} from ${info.sender}: "${choice}" (Index: ${choiceIndex})`);

                    // Remove from tracking and guard against duplicate processing
                    activePollsToMonitor.delete(pollId);
                    const shortPollId = pollId.split('_').pop() || pollId;
                    if (processedPollIds.has(shortPollId) || processedPollIds.has(pollId)) {
                        continue;
                    }
                    processedPollIds.add(pollId);
                    processedPollIds.add(shortPollId);

                    // FIX Bug #3: unmark on failure so vote_update can still retry
                    try {
                        await handleVoteSelection(info.chatId, info.sender, choice, choiceIndex, info.config, pollId);
                    } catch (handleErr) {
                        console.error(`[PollMonitor] handleVoteSelection failed for poll ${pollId}:`, handleErr.message);
                        processedPollIds.delete(pollId);
                        processedPollIds.delete(shortPollId);
                    }
                }
            }
        } catch (e) {
            if (!e.message.includes('idb failed')) {
                console.error(`[PollMonitor] Error checking poll ${pollId}:`, e.message);
            }
        }
    }
}

// Query active polls every 1.5 seconds
setInterval(checkActivePollVotes, 1500);

// Poll Vote Update event
async function handleVoteUpdate(vote) {
    // 1. Maintain test vote state
    const identities = await resolveIdentities(vote.voter);
    let sender = identities.phone || identities.lid || vote.voter.replace('@c.us', '').replace('@lid', '');
    const selected = vote.selectedOptions.map(opt => `${opt.name} (localId: ${opt.localId})`).join(', ');
    latestVote = {
        sender: sender,
        selected: selected || 'None (Deselected)',
        timestamp: new Date().toISOString()
    };
    console.log(`\n========================================`);
    console.log(`🗳️  POLL VOTE DETECTED!`);
    console.log(`📱 Pengirim: ${sender}`);
    console.log(`✅ Pilihan: ${latestVote.selected}`);
    console.log(`========================================\n`);

    // 2. Chatbot response logic
    const config = loadConfig();
    if (config.wa_master_enabled === false || config.chatbot_enabled === false) return;
    if (!vote.selectedOptions || vote.selectedOptions.length === 0) return;
    
    const pollId = vote.parentMsgKey ? vote.parentMsgKey._serialized || vote.parentMsgKey.id : null;
    if (pollId) {
        const shortPollId = pollId.split('_').pop() || pollId;
        if (processedPollIds.has(shortPollId) || processedPollIds.has(pollId)) {
            console.log(`[vote_update] Poll ${pollId} already processed, skipping.`);
            return;
        }
        // Mark as processed immediately to block the timer from interfering
        processedPollIds.add(pollId);
        processedPollIds.add(shortPollId);
    }

    // FIX Bug #1: vote.voter may be @lid format on newer WhatsApp — resolve to @c.us for sending
    let chatId = vote.voter;
    try {
        const voterContact = await client.getContactById(vote.voter);
        if (voterContact && voterContact.number) {
            chatId = `${voterContact.number}@c.us`;
            console.log(`[vote_update] Resolved chatId from voter ${vote.voter} → ${chatId}`);
        }
    } catch (e) {
        console.log(`[vote_update] Could not resolve contact for voter ${vote.voter}, using as-is`);
    }

    const selectedOpt = vote.selectedOptions && vote.selectedOptions.length > 0 ? vote.selectedOptions[0] : null;
    const choice = selectedOpt ? (selectedOpt.name || selectedOpt.title || String(selectedOpt)) : '';
    const choiceIndex = selectedOpt ? (selectedOpt.localId !== undefined ? selectedOpt.localId : 0) : 0;

    // FIX Bug #3: unmark from processedPollIds on failure so the timer can retry
    try {
        await handleVoteSelection(chatId, sender, choice, choiceIndex, config, pollId);
    } catch (e) {
        console.error('[vote_update] Error in handleVoteSelection:', e.message);
        if (pollId) {
            const shortPollId = pollId.split('_').pop() || pollId;
            processedPollIds.delete(pollId);
            processedPollIds.delete(shortPollId);
        }
    }
}

// Incoming message listener (Trigger Welcome Poll or status commands)
async function handleIncomingMessage(msg) {
    // 1. Ignore old/historical messages synced during startup / reconnect / relog
    if (msg.timestamp && msg.timestamp < (serviceStartTime - 10)) {
        return;
    }

    // 2. Ignore groups, status broadcasts, and self messages
    if (msg.from.endsWith('@g.us')) return;
    if (msg.from.endsWith('@broadcast')) return;
    if (msg.fromMe) return;

    const myWid = clientInfo?.wid?.user || '';
    if (myWid && (msg.from.includes(myWid) || (msg.author && msg.author.includes(myWid)))) {
        return;
    }

    // 3. Ignore non-chat system types (poll creations, receipts, security notices)
    if (['poll_creation', 'poll_response', 'e2ebuffer', 'notification_template', 'protocol', 'ciphertext'].includes(msg.type)) {
        return;
    }

    const config = loadConfig();
    if (config.wa_master_enabled === false || config.chatbot_enabled === false) return;

    const identities = await resolveIdentities(msg);
    const sender = identities.phone || identities.lid || msg.from.replace('@c.us', '').replace('@lid', '');

    // Use msg.from directly as chatId — for LID contacts this is @lid format which is required
    const chatId = msg.from;

    // Custom check: status [order_id]
    const msgText = msg.body ? msg.body.trim() : '';
    const msgTextLower = msgText.toLowerCase();

    // Check if we are waiting for an order ID from this user
    let state = getUserState(identities);
    if (state && state.waitingForOrderId) {
        if (msgTextLower.includes('batal') || msgTextLower.includes('kembali')) {
            state.waitingForOrderId = false;
            saveUserState(identities, state);
            await sendWelcomePoll(chatId, sender, config);
            return;
        }

        const numMatch = msgText.match(/\d+/);
        if (numMatch) {
            const orderId = parseInt(numMatch[0], 10);
            const port = config.api_port || 5001;
            const url = `http://localhost:${port}/api/wa/chatbot/status-cucian?order_id=${orderId}`;

            // Reset waiting state
            state.waitingForOrderId = false;
            saveUserState(identities, state);

            http.get(url, (res) => {
                let data = '';
                res.on('data', (chunk) => {
                    data += chunk;
                });
                res.on('end', async () => {
                    try {
                        const parsed = JSON.parse(data);
                        await sendResponseAsPoll(chatId, sender, parsed.message, null, config);
                    } catch (e) {
                        await sendResponseAsPoll(chatId, sender, 'Maaf Kak, terjadi kesalahan saat memproses data status Anda.', null, config);
                    }
                });
            }).on('error', async (err) => {
                console.error('[Chatbot] Error checking status by ID:', err.message);
                await sendResponseAsPoll(chatId, sender, 'Maaf Kak, gagal menghubungi server status laundry.', null, config);
            });
            return;
        } else {
            await sendBotMessage(chatId, 'Nomor nota tidak valid. Silakan ketik angka saja (contoh: *123*).\n\n*(Catatan: Nomor nota dapat dilihat di bagian paling atas kertas nota fisik Kakak, di sebelah tulisan *Order: #* atau *Nota #*)*\n\nKetik *batal* jika ingin kembali ke menu utama.');
            return;
        }
    }

    const statusMatch = msgTextLower.match(/^status\s*(\d+)$/);
    if (statusMatch) {
        const orderId = parseInt(statusMatch[1], 10);
        const port = config.api_port || 5001;
        const url = `http://localhost:${port}/api/wa/chatbot/status-cucian?order_id=${orderId}`;

        http.get(url, (res) => {
            let data = '';
            res.on('data', (chunk) => {
                data += chunk;
            });
            res.on('end', async () => {
                try {
                    const parsed = JSON.parse(data);
                    await sendResponseAsPoll(chatId, sender, parsed.message, null, config);
                } catch (e) {
                    await sendResponseAsPoll(chatId, sender, 'Maaf Kak, terjadi kesalahan saat memproses data status Anda.', null, config);
                }
            });
        }).on('error', async (err) => {
            console.error('[Chatbot] Error checking status by ID:', err.message);
            await sendResponseAsPoll(chatId, sender, 'Maaf Kak, gagal menghubungi server status laundry.', null, config);
        });
        return; // Skip welcome poll trigger
    }

    // Check if staff is chatting (cooldown from config, default 30 min)
    const lastStaffChat = staffChatCooldown.get(sender) || 0;
    const staffCooldownMs = (config.chatbot_staff_cooldown !== undefined ? config.chatbot_staff_cooldown : 30) * 60 * 1000;
    if (Date.now() - lastStaffChat < staffCooldownMs) {
        console.log(`[Chatbot] Mengabaikan chat dari ${sender} karena auto-reply sedang di-pause (staff manual message terdeteksi dalam 30 menit terakhir).`);
        return;
    }

    // --- FALLBACK OPTIONS MATCHING FOR TEXT INPUT ---
    if (state && state.currentOptions && state.currentOptions.length > 0) {
        let matchedOption = null;
        const cleanMsgText = msgTextLower.replace(/[^a-z0-9]/g, '');

        const numMatch = msgText.trim().match(/^(\d+)$/);
        if (numMatch) {
            const selectedIndex = parseInt(numMatch[1], 10) - 1;
            if (selectedIndex >= 0 && selectedIndex < state.currentOptions.length) {
                matchedOption = state.currentOptions[selectedIndex];
            }
        } else {
            matchedOption = state.currentOptions.find(opt => {
                const cleanOptLabel = opt.label.toLowerCase().replace(/[^a-z0-9]/g, '');
                // If input is short (less than 3 chars), enforce exact match
                if (cleanMsgText.length < 3) {
                    return cleanMsgText === cleanOptLabel;
                }
                return cleanMsgText.includes(cleanOptLabel) || cleanOptLabel.includes(cleanMsgText);
            });

            // Global keyphrase checks if no label matched directly
            if (!matchedOption) {
                if (cleanMsgText.length >= 3) {
                    if (cleanMsgText.includes('kembali') || cleanMsgText === 'menu') {
                        matchedOption = state.currentOptions.find(opt => opt.item.type === 'back' || opt.label.includes('Kembali'));
                    } else if (cleanMsgText.includes('staff') || cleanMsgText.includes('kasir') || cleanMsgText.includes('hubungi')) {
                        matchedOption = state.currentOptions.find(opt => opt.item.type === 'staff' || opt.label.includes('Staff') || opt.label.includes('Kasir'));
                    } else if (cleanMsgText.includes('tidakmenemukan') || cleanMsgText.includes('nota') || cleanMsgText.includes('lacak')) {
                        matchedOption = state.currentOptions.find(opt => opt.item.action === 'status_by_nota' || opt.label.includes('tidak menemukan') || opt.label.includes('Nota'));
                    }
                }
            }
        }

        if (matchedOption) {
            console.log(`[Chatbot] Text input matched option: "${matchedOption.label}" for sender ${sender}`);
            const choiceIndex = matchedOption.index !== undefined ? matchedOption.index : 0;

            await executeMenuItem(chatId, sender, matchedOption.item, choiceIndex, config);
            return; // Skip sending welcome poll
        }
    }

    // Cooldown logic (default 30 minutes if not configured or set to <= 0)
    const configuredCooldown = config.chatbot_welcome_cooldown;
    const cooldownMinutes = (configuredCooldown !== undefined && configuredCooldown > 0) ? configuredCooldown : 30;
    const welcomeCooldownMs = cooldownMinutes * 60 * 1000;
    const lastWelcomePoll = welcomePollCooldown.get(sender) || 0;

    const isExplicitGreeting = ['halo', 'hi', 'hai', 'menu', 'p', 'bantuan', 'start', 'mulai', 'info', 'selamat pagi', 'selamat siang', 'selamat sore', 'selamat malam', 'assalamualaikum'].some(greet => msgTextLower === greet || msgTextLower.startsWith(greet + ' ') || msgTextLower.endsWith(' ' + greet));

    // If cooldown active and not an explicit greeting request, don't spam welcome poll
    if (Date.now() - lastWelcomePoll < welcomeCooldownMs && !isExplicitGreeting) {
        return;
    }

    // Mark welcome poll as sent
    welcomePollCooldown.set(sender, Date.now());

    await sendWelcomePoll(chatId, sender, config);
}

// Detect staff manual chat to pause chatbot (message_create)
function handleMessageCreate(msg) {
    if (!msg || !msg.to) return;
    if (msg.fromMe && !msg.to.endsWith('@g.us')) {
        const to = msg.to.replace('@c.us', '').replace('@lid', '');
        const msgId = msg.id ? (typeof msg.id === 'object' ? (msg.id.id || msg.id._serialized) : String(msg.id)) : null;

        // If this is currently being sent by the bot, skip the manual staff message check completely
        if (activeSends.has(msg.to) || activeSends.has(to)) {
            return;
        }

        if (!msgId) return;

        // Delay processing to allow the client.sendMessage promise to resolve and register the ID
        setTimeout(() => {
            if (botSentMessageIds.has(msgId)) {
                botSentMessageIds.delete(msgId); // Clean up
                return;
            }
            if (activeSends.has(msg.to) || activeSends.has(to)) {
                return;
            }

            staffChatCooldown.set(to, Date.now());
            console.log(`[Chatbot] Staff manual message detected. Chatbot auto-reply paused for ${to} for 30 minutes.`);
        }, 1500);
    }
}

function onAuthenticated() {
    console.log('[WA] Authenticated successfully (session saved)');
    markAuthenticated(true);
}

async function onAuthFailure(msg) {
    console.error('[WA] Authentication failed / session expired:', msg);
    await handleSessionExpired(`AUTH_FAILURE: ${msg || 'expired'}`, { clearFiles: true });
}

async function onDisconnected(reason) {
    console.log('[WA] Disconnected:', reason);
    isReady = false;
    isInitializing = false;
    clientInfo = null;
    currentQR = null;
    currentQRDataUrl = null;
    cdpSession = null;
    cdpWindowId = null;

    if (isIntentionalDestroy || isDestroying) return;

    // If logged out from phone/device, navigation redirect, conflict, or QR retries exhausted:
    // destroy Chrome FIRST, purge session cleanly, enter needs_relogin, and NEVER auto-restart!
    if (isFatalSessionReason(reason)) {
        await handleSessionExpired(reason, { clearFiles: true });
        return;
    }

    if (!shouldAutoReconnectTransient({
        isIntentionalDestroy,
        isDestroying,
        needsRelogin: needsRelogin || isHandlingSessionExpiry,
        hasSavedSession: hasSavedSession(),
        reconnectFailures,
    })) {
        waState = hasSavedSession() ? 'error' : 'needs_relogin';
        lastDisconnectReason = String(reason || 'DISCONNECTED');
        console.log('[WA] Auto-reconnect skipped (needs_relogin / no valid auth flag / max retries reached).');
        return;
    }

    reconnectFailures++;
    const delayMs = computeReconnectDelayMs(reconnectFailures);
    if (!reconnectTimer) {
        console.log(`[WA] Attempting transient reconnect in background in ${delayMs / 1000}s (attempt ${reconnectFailures}/2)...`);
        reconnectTimer = setTimeout(() => {
            reconnectTimer = null;
            if (!isReady && !isInitializing && !needsRelogin && hasSavedSession()) {
                initializeClient({ showWindow: false });
            }
        }, delayMs);
    }
}

// --- API Endpoints ---

/**
 * GET /open-gui
 * Explicit user action: clears needs_relogin lockout and opens/focuses WhatsApp Web GUI once
 */
app.get('/open-gui', (req, res) => {
    lastRequestTime = Date.now();
    res.json({ success: true, message: 'Membuka jendela WhatsApp Web (QR)...' });

    (async () => {
        try {
            shouldShowWindowOnReady = true;
            const browserAlive = Boolean(client && client.pupBrowser && client.pupBrowser.isConnected());
            const hasLiveQr = Boolean(currentQR || currentQRDataUrl);
            const initAgeMs = lastInitAttemptAt > 0 ? Math.max(0, Date.now() - lastInitAttemptAt) : 0;
            const guiAction = shouldOpenGuiTriggerAction({
                browserAlive,
                isReady,
                isInitializing,
                hasLoginWatcher: Boolean(loginPageWatchTimer),
                waState,
                hasLiveQr,
                currentClientHasUnlimitedQr,
                initAgeMs,
            });

            if (guiAction === 'show_only') {
                console.log(`[WA GUI] Showing existing WhatsApp window (isReady=${isReady}, state=${waState})...`);
                await showWhatsAppWindow();
                return;
            }

            if (guiAction === 'probe_and_recover' && client) {
                console.log(`[WA GUI] Browser terbuka namun belum ready (state=${waState}, isInitializing=${isInitializing}, age=${Math.round(initAgeMs / 1000)}s). Menampilkan jendela & memulihkan sinkronisasi...`);
                await showWhatsAppWindow();
                const recovered = await recoverReadyState(client, 'open-gui');
                if (recovered || isReady) {
                    console.log('[WA GUI] Sinkronisasi WhatsApp berhasil dipulihkan tanpa restart jendela!');
                    return;
                }
                const stillAlive = Boolean(client && client.pupBrowser && client.pupBrowser.isConnected());
                const liveQrNow = Boolean(currentQR || currentQRDataUrl);
                if (stillAlive && !isReady && !readySyncWatchTimer && !loginPageWatchTimer) {
                    startReadySyncWatcher(client);
                }
                if (!stillAlive || (waState === 'initializing' && !liveQrNow && initAgeMs >= 45000)) {
                    console.log('[WA GUI] Browser macet di initializing tanpa QR/chat. Membuka ulang jendela WhatsApp Web bersih...');
                    isInitializing = false;
                    await initializeClient({ showWindow: true, force: true, allowUnlimitedQr: true });
                }
                return;
            }

            console.log(`[WA GUI] Explicit open requested (action=${guiAction}, browserAlive=${browserAlive}, state=${waState}, unlimitedQr=${currentClientHasUnlimitedQr}). Opening fresh WhatsApp Web QR window...`);
            isInitializing = false;
            await initializeClient({ showWindow: true, force: true, allowUnlimitedQr: true });
        } catch (e) {
            console.error('[WA GUI] Error opening GUI:', e.message);
            isInitializing = false;
            await initializeClient({ showWindow: true, force: true, allowUnlimitedQr: true });
        }
    })();
});

/**
 * POST /reconnect
 * Explicit manual reconnect trigger without wiping session files unless user calls /logout
 */
app.post('/reconnect', (req, res) => {
    lastRequestTime = Date.now();
    if (isReady) {
        return res.json({ success: true, state: waState, message: 'WhatsApp sudah terhubung.' });
    }
    if (isInitializing) {
        return res.json({ success: true, state: waState, message: 'WhatsApp sedang menghubungkan...' });
    }
    initializeClient({ showWindow: Boolean(req.body?.showWindow), force: true });
    res.json({ success: true, state: 'initializing', message: 'Memulai ulang koneksi WhatsApp (1x percobaan)...' });
});

/**
 * POST /logout and GET /logout
 * Disconnects WhatsApp, purges expired session files, and resets client to clean state
 */
app.all('/logout', async (req, res) => {
    lastRequestTime = Date.now();
    console.log('[WA API] Permintaan logout & bersihkan sesi diterima.');
    try {
        await executeLogout();
        res.json({
            success: true,
            needs_relogin: true,
            state: waState,
            message: 'Akun WhatsApp berhasil dikeluarkan dan sesi lama dibersihkan. Klik "Buka WhatsApp Web" untuk scan QR baru.'
        });
    } catch (e) {
        console.error('[WA API] Error during logout:', e.message);
        res.status(500).json({ success: false, error: e.message });
    }
});

/**
 * GET /status
 * Returns the current WhatsApp connection status
 */
app.get('/status', (req, res) => {
    lastRequestTime = Date.now();
    // Self-heal if browser is alive & logged in while readySyncWatcher was stopped
    if (
        !isReady &&
        client &&
        client.pupBrowser &&
        client.pupBrowser.isConnected() &&
        !readySyncWatchTimer &&
        !loginPageWatchTimer &&
        !isDestroying &&
        !isHandlingSessionExpiry &&
        (waState === 'initializing' || waState === 'qr_ready')
    ) {
        startReadySyncWatcher(client);
    }
    const phoneNumber = clientInfo?.wid?.user || null;
    res.json({
        connected: isReady,
        state: isReady ? 'ready' : waState,
        needs_relogin: needsRelogin,
        reason: lastDisconnectReason,
        error: lastInitError,
        phone: phoneNumber ? `+${phoneNumber}` : null,
        platform: clientInfo?.platform || null,
        pushname: clientInfo?.pushname || null
    });
});

/**
 * POST /shutdown
 * Gracefully closes Puppeteer Chromium and exits Node.js cleanly (prevents orphan Chrome locks)
 */
app.post('/shutdown', (req, res) => {
    res.json({ success: true, message: 'Shutting down WhatsApp service cleanly...' });
    setTimeout(() => {
        gracefulExit('HTTP /shutdown');
    }, 50);
});

/**
 * GET /debug/db
 * Returns a dump of browser-side poll and message collections
 */
app.get('/debug/db', async (req, res) => {
    if (!isReady || !client.pupPage) {
        return res.json({ error: 'Client not ready' });
    }
    try {
        const data = await client.pupPage.evaluate(async () => {
            try {
                const results = {};
                const schema = window.require('WAWebPollsVotesSchema');
                if (schema.getTable) {
                    const table = schema.getTable();
                    const items = await table.all();
                    results.votes = items.map(item => {
                        const cleanItem = { ...item };
                        if (cleanItem.selectedOptionLocalIds) {
                            cleanItem.selectedOptionLocalIds = Array.from(new Uint8Array(cleanItem.selectedOptionLocalIds));
                        }
                        if (cleanItem.sender) {
                            cleanItem.sender = cleanItem.sender._serialized || cleanItem.sender.toString() || cleanItem.sender;
                        }
                        if (cleanItem.id) {
                            cleanItem.id = cleanItem.id._serialized || cleanItem.id.toString() || cleanItem.id;
                        }
                        return cleanItem;
                    });
                }
                return results;
            } catch (e) {
                return { error: e.message };
            }
        });
        res.json(data);
    } catch (e) {
        res.json({ error: e.message });
    }
});

/**
 * GET /debug/unpause
 * Clears the staff manual message cooldown for testing purposes
 */
app.get('/debug/unpause', (req, res) => {
    staffChatCooldown.clear();
    console.log('[Chatbot] All chatbot pauses cleared via debug endpoint!');
    res.json({
        success: true,
        message: 'Semua jeda/pause chatbot telah dihapus. Bot siap merespon kembali!'
    });
});

/**
 * POST /send
 * Send a WhatsApp message
 * Body: { phone: "628xxx", message: "Hello!" }
 */
app.post('/send', async (req, res) => {
    const { phone, message } = req.body;

    if (!phone || !message) {
        return res.status(400).json({
            success: false,
            error: 'Missing phone or message'
        });
    }

    const config = loadConfig();
    if (config.wa_master_enabled === false) {
        return res.json({
            success: true,
            skipped: true,
            message: 'WhatsApp sending skipped (wa_master_enabled is false)'
        });
    }

    // Wait briefly ONLY if an initialization is already actively running
    if (!isReady && isInitializing) {
        console.log('[WA] Client is currently initializing, waiting briefly before sending...');
        for (let i = 0; i < 20; i++) {
            await new Promise(r => setTimeout(r, 500));
            if (isReady || needsRelogin || !isInitializing) break;
        }
    }

    // Do NOT spawn or restart Chrome from /send when logged out/expired/disconnected.
    // Returning 503 safely stores messages in Rust backend wa_outbox until user logs in again.
    if (!isReady) {
        const errMsg = needsRelogin
            ? 'Sesi WhatsApp berakhir / terlogout. Pesan disimpan ke antrian outbox — silakan klik "Buka WhatsApp Web" untuk scan QR ulang.'
            : 'WhatsApp belum siap. Pesan disimpan ke antrian outbox tanpa me-restart browser.';
        return res.status(503).json({
            success: false,
            needs_relogin: needsRelogin,
            state: waState,
            error: errMsg
        });
    }

    try {
        // Normalize phone: remove + and ensure format is 628xxx
        let cleanPhone = phone.toString().replace(/\+/g, '').replace(/-/g, '').replace(/ /g, '');
        if (cleanPhone.startsWith('0')) {
            cleanPhone = '62' + cleanPhone.substring(1);
        }

        // WhatsApp Web JS requires format: 628xxx@c.us
        const chatId = `${cleanPhone}@c.us`;
        
        // Check if number is registered on WhatsApp
        const isRegistered = await client.isRegisteredUser(chatId);
        if (!isRegistered) {
            return res.json({
                success: false,
                error: `Nomor ${phone} tidak terdaftar di WhatsApp`
            });
        }

        // Send the message
        const result = await sendBotMessage(chatId, message);

        console.log(`[WA] Message sent to ${cleanPhone}: "${message.substring(0, 50)}..."`);

        const serializedId = result && result.id
            ? (typeof result.id === 'object' ? (result.id._serialized || result.id.id) : String(result.id))
            : 'msg_' + Date.now();

        res.json({
            success: true,
            messageId: serializedId,
            timestamp: new Date().toISOString()
        });
    } catch (error) {
        console.error(`[WA] Error sending to ${phone}:`, error.message);
        res.json({
            success: false,
            error: error.message
        });
    }
});

/**
 * GET /qr
 * Returns the current QR code as a base64 image (for display in Flutter app)
 */
app.get('/qr', async (req, res) => {
    lastRequestTime = Date.now();
    // STRICTLY read-only: NEVER restart Chrome from /qr polling!
    if (shouldAutoInitOnQr({
        isReady,
        isInitializing,
        isDestroying,
        hasQr: Boolean(currentQR || currentQRDataUrl),
        needsRelogin,
        hasSavedSession: hasSavedSession(),
        lastInitAttemptAt,
        nowMs: Date.now(),
    })) {
        initializeClient({ showWindow: false });
    }

    if (isReady) {
        return res.json({
            connected: true,
            state: 'ready',
            needs_relogin: false,
            message: 'WhatsApp sudah terhubung, tidak perlu scan QR'
        });
    }

    if (!currentQR && currentQRDataUrl) {
        return res.json({
            connected: false,
            state: 'qr_ready',
            needs_relogin: true,
            reason: lastDisconnectReason,
            qr: currentQRDataUrl,
            message: 'Scan QR code ini menggunakan WhatsApp di HP Anda (jendela WA tetap terbuka menunggu login).'
        });
    }

    if (!currentQR) {
        const msg = needsRelogin
            ? 'Sesi WhatsApp berakhir / belum login. Klik tombol "Buka WhatsApp Web" di atas untuk menampilkan QR baru (auto-restart dimatikan).'
            : isInitializing
                ? 'Menghubungkan WhatsApp Web, tunggu beberapa detik...'
                : 'WhatsApp terputus. Klik "Buka WhatsApp Web" untuk menghubungkan ulang.';
        return res.json({
            connected: false,
            state: waState,
            needs_relogin: needsRelogin,
            reason: lastDisconnectReason,
            error: lastInitError,
            qr: null,
            message: msg
        });
    }

    try {
        const qrDataUrl = await QRCode.toDataURL(currentQR, {
            width: 300,
            margin: 2,
            color: {
                dark: '#000000',
                light: '#ffffff'
            }
        });

        res.json({
            connected: false,
            state: 'qr_ready',
            needs_relogin: needsRelogin,
            qr: qrDataUrl,
            message: 'Scan QR code ini menggunakan WhatsApp di HP Anda'
        });
    } catch (error) {
        res.status(500).json({
            error: 'Failed to generate QR image',
            message: error.message
        });
    }
});

/**
 * GET /health
 * Simple health check endpoint
 */
app.get('/health', (req, res) => {
    res.json({ status: 'ok', uptime: process.uptime() });
});

/**
 * GET /test-poll
 * Sends a single-choice test poll to custom phone number (or fallback)
 */
app.get('/test-poll', async (req, res) => {
    if (!isReady) {
        return res.status(503).json({ success: false, error: 'WhatsApp not connected. Please scan QR code first.' });
    }
    try {
        let phone = req.query.phone || '6289522584477';
        // Bersihkan karakter non-digit
        phone = phone.replace(/[^0-9]/g, '');
        
        if (!phone) {
            return res.status(400).json({ success: false, error: 'Nomor HP tujuan tidak valid!' });
        }
        
        if (!phone.endsWith('@c.us')) {
            phone = phone + '@c.us';
        }
        
        const config = loadConfig();
        const menu = config.chatbot_menu || [];
        const options = menu.map(item => item.label);
        const storeName = config.biz_name || config.store_name || 'Smart Laundry';
        const welcomeTitle = config.chatbot_welcome_message || `Halo! Selamat datang di ${storeName}. 😊 Ada yang bisa kami bantu?`;
        const pollOptions = options.length > 0 ? options : ['🧺 Cek Status Cucian Saya', '💰 Daftar Harga & Layanan', '📅 Jam Operasional & Lokasi', '📞 Hubungi Staff (Kasir)'];

        const poll = new Poll(
            welcomeTitle,
            pollOptions,
            { allowMultipleAnswers: false } // Only select one answer
        );
        await sendBotMessage(phone, poll);
        res.json({ success: true, message: `Poll successfully sent to ${phone.split('@')[0]}` });
    } catch (error) {
        console.error('[WA] Error sending test poll:', error.message);
        res.status(500).json({ success: false, error: error.message });
    }
});

/**
 * GET /test-poll-result
 * Returns the latest poll vote from memory
 */
app.get('/test-poll-result', (req, res) => {
    res.json(latestVote);
});

app.get('/debug-contact', async (req, res) => {
    const jid = req.query.jid || '207439001555052@lid';
    try {
        const contact = await client.getContactById(jid);
        res.json({
            jid: jid,
            contact: contact,
            keys: Object.keys(contact),
            formattedNumber: await client.getFormattedNumber(jid).catch(e => e.message),
            numberId: await client.getNumberId(jid).catch(e => e.message)
        });
    } catch (e) {
        res.status(500).json({ error: e.message });
    }
});

// Periodic background check to recover ONLY valid non-expired sessions on transient drops
setInterval(() => {
    if (shouldAutoInitOnWatchdog({
        isReady,
        isInitializing,
        isDestroying: isDestroying || isHandlingSessionExpiry,
        hasQr: Boolean(currentQR || currentQRDataUrl),
        needsRelogin,
        hasSavedSession: hasSavedSession(),
        reconnectFailures,
        lastInitAttemptAt,
        nowMs: Date.now(),
    })) {
        console.log('[WA] Saved session detected after transient drop. Recovering once in background...');
        initializeClient({ showWindow: false });
    }
}, 30000);

// --- Start Server ---
app.listen(PORT, '127.0.0.1', () => {
    console.log(`\n[WA Service] Berjalan di http://localhost:${PORT}`);
    if (hasSavedSession()) {
        console.log('[WA Service] Sesi tersimpan ditemukan. Menghubungkan di background...\n');
        initializeClient({ showWindow: false });
    } else {
        needsRelogin = true;
        waState = 'needs_relogin';
        lastDisconnectReason = 'NO_SESSION';
        console.log('[WA Service] Belum ada sesi login. Standby menunggu klik "Buka WhatsApp Web" (tanpa auto-restart).\n');
    }
});

// Graceful shutdown
process.on('SIGINT', () => {
    gracefulExit('SIGINT');
});
process.on('SIGTERM', () => {
    gracefulExit('SIGTERM');
});
