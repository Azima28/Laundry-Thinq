#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "flutter_window.h"
#include "utils.h"

namespace {

constexpr const wchar_t kSingleInstanceMutexName[] =
    L"Local\\SmartLaundryPOS_SingleInstance_Mutex_C481A67B";
constexpr const wchar_t kMainWindowClassName[] = L"FLUTTER_RUNNER_WIN32_WINDOW";
constexpr const wchar_t kMainWindowTitle[] = L"Smart Laundry POS";

void FocusExistingSmartLaundryWindow() {
  HWND existing_hwnd = nullptr;
  for (int attempt = 0; attempt < 10 && existing_hwnd == nullptr; ++attempt) {
    existing_hwnd = ::FindWindowW(kMainWindowClassName, kMainWindowTitle);
    if (existing_hwnd == nullptr) {
      ::Sleep(100);
    }
  }
  if (existing_hwnd == nullptr) {
    return;
  }

  DWORD target_pid = 0;
  ::GetWindowThreadProcessId(existing_hwnd, &target_pid);
  if (target_pid != 0) {
    ::AllowSetForegroundWindow(target_pid);
  }
  if (::IsIconic(existing_hwnd)) {
    ::ShowWindow(existing_hwnd, SW_RESTORE);
  } else if (!::IsWindowVisible(existing_hwnd)) {
    ::ShowWindow(existing_hwnd, SW_SHOW);
  }
  ::BringWindowToTop(existing_hwnd);
  ::SetForegroundWindow(existing_hwnd);
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Enforce single running instance per user session (Win7/Win10/Win11 native)
  HANDLE hSingleInstanceMutex =
      ::CreateMutexW(nullptr, TRUE, kSingleInstanceMutexName);
  const DWORD mutex_err = ::GetLastError();
  const bool already_running =
      (hSingleInstanceMutex != nullptr && mutex_err == ERROR_ALREADY_EXISTS) ||
      (hSingleInstanceMutex == nullptr && mutex_err == ERROR_ACCESS_DENIED);
  if (already_running) {
    FocusExistingSmartLaundryWindow();
    if (hSingleInstanceMutex != nullptr) {
      ::CloseHandle(hSingleInstanceMutex);
    }
    return EXIT_SUCCESS;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  // Automatically terminate all child processes (Python main.exe and Node.js wa_service) when Flutter exits
  HANDLE hJob = ::CreateJobObject(nullptr, nullptr);
  if (hJob != nullptr) {
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION jeli = { 0 };
    jeli.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | JOB_OBJECT_LIMIT_SILENT_BREAKAWAY_OK;
    ::SetInformationJobObject(hJob, JobObjectExtendedLimitInformation, &jeli, sizeof(jeli));
    ::AssignProcessToJobObject(hJob, ::GetCurrentProcess());
  }

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(kMainWindowTitle, origin, size)) {
    ::CoUninitialize();
    if (hSingleInstanceMutex != nullptr) {
      ::ReleaseMutex(hSingleInstanceMutex);
      ::CloseHandle(hSingleInstanceMutex);
    }
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  if (hSingleInstanceMutex != nullptr) {
    ::ReleaseMutex(hSingleInstanceMutex);
    ::CloseHandle(hSingleInstanceMutex);
  }
  return EXIT_SUCCESS;
}
