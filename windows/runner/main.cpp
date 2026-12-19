#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <shlobj.h>
#include <windows.h>

#include <string>

#include "flutter_window.h"
#include "utils.h"

// One Burrow per Windows session, so two copies never fight over the same
// tunnel. A second launch ("Open with Burrow", a double-clicked .ovpn)
// hands its file arguments to the running copy through
// %LOCALAPPDATA%\Burrow\inbox (see lib/platform/inbox.dart), brings its
// window forward (it may be hidden in the tray) and exits.

static bool ActivateRunningInstance() {
  HWND existing = ::FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW", L"Burrow");
  if (existing == nullptr) return false;
  ::ShowWindow(existing, ::IsIconic(existing) ? SW_RESTORE : SW_SHOW);
  ::SetForegroundWindow(existing);
  return true;
}

static std::wstring InboxDirectory() {
  PWSTR local = nullptr;
  if (FAILED(::SHGetKnownFolderPath(FOLDERID_LocalAppData, 0, nullptr, &local))) {
    return L"";
  }
  std::wstring dir(local);
  ::CoTaskMemFree(local);
  dir += L"\\Burrow";
  ::CreateDirectoryW(dir.c_str(), nullptr);
  dir += L"\\inbox";
  ::CreateDirectoryW(dir.c_str(), nullptr);
  return dir;
}

static void ForwardArguments() {
  int argc = 0;
  LPWSTR* argv = ::CommandLineToArgvW(::GetCommandLineW(), &argc);
  if (argv == nullptr) return;
  std::wstring dir = argc > 1 ? InboxDirectory() : L"";
  for (int i = 1; i < argc && !dir.empty(); ++i) {
    std::string utf8 = Utf8FromUtf16(argv[i]);
    if (utf8.empty()) continue;
    // Write under a temporary name, then rename: the app only reads .path.
    std::wstring base = dir + L"\\" + std::to_wstring(::GetTickCount64()) +
                        L"-" + std::to_wstring(::GetCurrentProcessId()) +
                        L"-" + std::to_wstring(i);
    std::wstring tmp = base + L".tmp";
    HANDLE f = ::CreateFileW(tmp.c_str(), GENERIC_WRITE, 0, nullptr,
                             CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (f == INVALID_HANDLE_VALUE) continue;
    DWORD written = 0;
    ::WriteFile(f, utf8.data(), static_cast<DWORD>(utf8.size()), &written,
                nullptr);
    ::CloseHandle(f);
    ::MoveFileExW(tmp.c_str(), (base + L".path").c_str(),
                  MOVEFILE_REPLACE_EXISTING);
  }
  ::LocalFree(argv);
}

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  HANDLE single_instance =
      ::CreateMutexW(nullptr, TRUE, L"Local\\Burrow-SingleInstance");
  if (single_instance != nullptr && ::GetLastError() == ERROR_ALREADY_EXISTS) {
    ForwardArguments();
    // The first instance may still be creating its window: retry briefly.
    for (int i = 0; i < 20 && !ActivateRunningInstance(); ++i) ::Sleep(100);
    ::CloseHandle(single_instance);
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

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(460, 760);
  if (!window.Create(L"Burrow", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  if (single_instance != nullptr) {
    ::ReleaseMutex(single_instance);
    ::CloseHandle(single_instance);
  }
  return EXIT_SUCCESS;
}
