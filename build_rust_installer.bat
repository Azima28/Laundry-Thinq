@echo off
setlocal
echo ================================================================
echo    SMART LAUNDRY POS v3.0.0 (RUST) - PRODUCTION INSTALLER
echo ================================================================
echo.

echo [1/3] Checking Node.js WhatsApp Service Dependencies...
if not exist "wa_service\node_modules\express" (
    set "PUPPETEER_SKIP_DOWNLOAD=true"
    set "PUPPETEER_SKIP_CHROMIUM_DOWNLOAD=true"
    pushd wa_service
    call npm ci --omit=dev --no-audit --no-fund
    if %ERRORLEVEL% NEQ 0 (
        popd
        echo [ERROR] Gagal install dependencies wa_service!
        exit /b %ERRORLEVEL%
    )
    popd
)
echo.

echo [2/3] Building Smart Laundry POS (React + Rust + Tauri v2 Release)...
taskkill /F /IM smart_laundry_pos.exe /T >nul 2>&1
pushd smart_laundry_rust
call npx tauri build --no-bundle -- --offline
if %ERRORLEVEL% NEQ 0 (
    popd
    echo [ERROR] Gagal build release smart_laundry_pos.exe!
    exit /b %ERRORLEVEL%
)
popd
echo.

echo [3/3] Compiling Windows Installer via Inno Setup 6...
set "INNO_PATH=%LOCALAPPDATA%\Programs\Inno Setup 6\ISCC.exe"
if not exist "%INNO_PATH%" (
    set "INNO_PATH=C:\Program Files (x86)\Inno Setup 6\ISCC.exe"
)
if not exist "%INNO_PATH%" (
    set "INNO_PATH=C:\Program Files\Inno Setup 6\ISCC.exe"
)

if exist "%INNO_PATH%" (
    "%INNO_PATH%" installer_setup_rust.iss
    if %ERRORLEVEL% NEQ 0 (
        echo [ERROR] Gagal mengompilasi installer Inno Setup!
        exit /b %ERRORLEVEL%
    )
    echo.
    echo ================================================================
    echo   SUKSES! Installer siap di folder: installer_output\
    echo ================================================================
) else (
    echo [ERROR] Inno Setup Compiler (ISCC.exe) tidak ditemukan!
    exit /b 1
)
