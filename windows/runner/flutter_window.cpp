#include "flutter_window.h"

#include <windows.h>

#include <optional>
#include <string>
#include <variant>
#include <vector>

#include "flutter/generated_plugin_registrant.h"

namespace {

constexpr wchar_t kStartupRunKey[] =
    L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
constexpr wchar_t kStartupValueName[] = L"LocalDrop";
constexpr wchar_t kStartupServerValueName[] = L"LocalDropServer";

LONG ConfigureStartup(bool enabled, bool start_in_tray,
                      const wchar_t* value_name) {
  HKEY key = nullptr;
  const REGSAM access = KEY_SET_VALUE;
  LONG status = enabled
                    ? RegCreateKeyExW(HKEY_CURRENT_USER, kStartupRunKey, 0,
                                      nullptr, REG_OPTION_NON_VOLATILE, access,
                                      nullptr, &key, nullptr)
                    : RegOpenKeyExW(HKEY_CURRENT_USER, kStartupRunKey, 0,
                                    access, &key);

  if (!enabled) {
    if (status == ERROR_FILE_NOT_FOUND || status == ERROR_PATH_NOT_FOUND) {
      return ERROR_SUCCESS;
    }
    if (status != ERROR_SUCCESS) {
      return status;
    }
    status = RegDeleteValueW(key, value_name);
    RegCloseKey(key);
    return status == ERROR_FILE_NOT_FOUND ? ERROR_SUCCESS : status;
  }
  if (status != ERROR_SUCCESS) {
    return status;
  }

  std::vector<wchar_t> executable_path(32768);
  const DWORD path_length = GetModuleFileNameW(
      nullptr, executable_path.data(),
      static_cast<DWORD>(executable_path.size()));
  if (path_length == 0) {
    RegCloseKey(key);
    return GetLastError();
  }
  if (path_length >= executable_path.size()) {
    RegCloseKey(key);
    return ERROR_INSUFFICIENT_BUFFER;
  }

  std::wstring command = L"\"";
  command.append(executable_path.data(), path_length);
  command += start_in_tray ? L"\" --start-in-tray" : L"\"";
  status = RegSetValueExW(
      key, value_name, 0, REG_SZ,
      reinterpret_cast<const BYTE*>(command.c_str()),
      static_cast<DWORD>((command.size() + 1) * sizeof(wchar_t)));
  RegCloseKey(key);
  return status;
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project,
                             bool start_hidden)
    : project_(project), start_hidden_(start_hidden) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  platform_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "localdrop/platform",
          &flutter::StandardMethodCodec::GetInstance());
  platform_channel_->SetMethodCallHandler(
      [](const flutter::MethodCall<flutter::EncodableValue>& call,
         std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
             result) {
        if (call.method_name() != "configureStartup") {
          result->NotImplemented();
          return;
        }

        const auto* arguments =
            std::get_if<flutter::EncodableMap>(call.arguments());
        if (arguments == nullptr) {
          result->Error("invalid_arguments", "Startup settings are missing.");
          return;
        }
        const auto enabled_entry =
            arguments->find(flutter::EncodableValue("enabled"));
        const auto tray_entry =
            arguments->find(flutter::EncodableValue("startInTray"));
        if (enabled_entry == arguments->end() ||
            tray_entry == arguments->end()) {
          result->Error("invalid_arguments", "Startup settings are incomplete.");
          return;
        }
        const auto* enabled = std::get_if<bool>(&enabled_entry->second);
        const auto* start_in_tray = std::get_if<bool>(&tray_entry->second);
        if (enabled == nullptr || start_in_tray == nullptr) {
          result->Error("invalid_arguments", "Startup settings are invalid.");
          return;
        }

        bool server = false;
        const auto server_entry =
            arguments->find(flutter::EncodableValue("server"));
        if (server_entry != arguments->end()) {
          const auto* server_value = std::get_if<bool>(&server_entry->second);
          if (server_value == nullptr) {
            result->Error("invalid_arguments", "Startup settings are invalid.");
            return;
          }
          server = *server_value;
        }

        const LONG status =
            ConfigureStartup(*enabled, *start_in_tray,
                             server ? kStartupServerValueName
                                    : kStartupValueName);
        if (status != ERROR_SUCCESS) {
          result->Error("startup_registration_failed",
                        "Windows could not update the startup registration.");
          return;
        }
        result->Success();
      });
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    if (!start_hidden_) {
      this->Show();
    }
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  platform_channel_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
