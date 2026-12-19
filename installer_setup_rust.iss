; Inno Setup Script for Smart Laundry POS Desktop (Rust + Tauri v2)
; Upgrades seamlessly over legacy v2.x installations while preserving %APPDATA%\SmartLaundry data

#define MyAppName "Smart Laundry POS"
#define MyAppVersion "3.0.0"
#define MyAppPublisher "Smart Laundry Team"
#define MyAppURL "https://smartlaundry.local"
#define MyAppExeName "smart_laundry_pos.exe"

[Setup]
AppId={{C481A67B-6F5D-4F71-B88E-632D15792F01}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher={#MyAppPublisher}
AppPublisherURL={#MyAppURL}
AppSupportURL={#MyAppURL}
AppUpdatesURL={#MyAppURL}
DefaultDirName={autopf}\SmartLaundryPOS
DisableProgramGroupPage=yes
PrivilegesRequired=admin
PrivilegesRequiredOverridesAllowed=dialog
OutputDir=installer_output
OutputBaseFilename=SmartLaundry_POS_Setup_v{#MyAppVersion}
SetupIconFile=smart_laundry_rust\src-tauri\icons\icon.ico
Compression=lzma2/ultra64
SolidCompression=yes
WizardStyle=modern

CloseApplications=yes
CloseApplicationsFilter=*.exe,*.dll
RestartApplications=no

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[InstallDelete]
; Remove obsolete legacy Flutter + Python binaries on upgrade while leaving user AppData untouched
Type: files; Name: "{app}\flutter_application_1.exe"
Type: files; Name: "{app}\flutter_windows.dll"
Type: files; Name: "{app}\main.exe"
Type: filesandordirs; Name: "{app}\data"

[Files]
; Tauri + Pure Rust Desktop Release Binary
Source: "smart_laundry_rust\src-tauri\target\release\{#MyAppExeName}"; DestDir: "{app}"; Flags: ignoreversion
; WhatsApp Web Node.js Microservice (includes node.exe, index.js, and production node_modules)
Source: "wa_service\*"; DestDir: "{app}\wa_service"; Flags: ignoreversion recursesubdirs createallsubdirs; Excludes: "node_modules\.cache\*,*.log,.wwebjs_auth\*,*.bak,*.d.ts,*.md,*.map,*.tsbuildinfo,*.tgz"
; Documentation / SmartPlug helper scripts
Source: "smartplug_controller\*.md"; DestDir: "{app}\smartplug_controller"; Flags: ignoreversion onlyifdoesntexist

[Icons]
Name: "{autoprograms}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; WorkingDir: "{app}"; IconFilename: "{app}\{#MyAppExeName}"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; WorkingDir: "{app}"; IconFilename: "{app}\{#MyAppExeName}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#MyAppExeName}"; WorkingDir: "{app}"; Description: "{cm:LaunchProgram,{#StringChange(MyAppName, '&', '&&')}}"; Flags: nowait postinstall skipifsilent

[UninstallDelete]
Type: filesandordirs; Name: "{app}\*.log"
Type: filesandordirs; Name: "{app}\wa_service\*.log"

[Code]
procedure KillRunningProcesses();
var
  ResultCode: Integer;
begin
  Exec('taskkill.exe', '/F /IM smart_laundry_pos.exe /T', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  Exec('taskkill.exe', '/F /IM flutter_application_1.exe /T', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  Exec('taskkill.exe', '/F /IM main.exe /T', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  Exec('taskkill.exe', '/F /IM node.exe /T', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  Exec('taskkill.exe', '/F /IM wa_service.exe /T', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  Exec('taskkill.exe', '/F /IM "Smart Laundry POS.exe" /T', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  Sleep(500);
end;

function InitializeSetup(): Boolean;
begin
  KillRunningProcesses();
  Result := True;
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  KillRunningProcesses();
  Result := '';
end;

procedure InitializeUninstallProgressForm();
begin
  KillRunningProcesses();
end;
