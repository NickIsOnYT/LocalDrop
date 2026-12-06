#include "flutter_window.h"

#include <windows.h>

#include <cstring>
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

std::string WideToUtf8(const wchar_t* value, size_t length) {
  if (value == nullptr || length == 0) return {};
  const int size = WideCharToMultiByte(CP_UTF8, 0, value,
                                       static_cast<int>(length), nullptr, 0,
                                       nullptr, nullptr);
  if (size <= 0) return {};
  std::string result(size, '\0');
  WideCharToMultiByte(CP_UTF8, 0, value, static_cast<int>(length),
                      result.data(), size, nullptr, nullptr);
  return result;
}

flutter::EncodableValue EmptyClipboardPayload() {
  flutter::EncodableMap map;
  map[flutter::EncodableValue("type")] = flutter::EncodableValue("empty");
  return flutter::EncodableValue(map);
}

bool ReadClipboardFiles(flutter::EncodableValue* payload) {
  HANDLE handle = GetClipboardData(CF_HDROP);
  if (handle == nullptr) return false;
  const HDROP drop = static_cast<HDROP>(handle);
  const UINT count = DragQueryFileW(drop, 0xFFFFFFFF, nullptr, 0);
  if (count == 0) return false;

  std::vector<flutter::EncodableValue> files;
  files.reserve(count);
  for (UINT index = 0; index < count; ++index) {
    const UINT length = DragQueryFileW(drop, index, nullptr, 0);
    if (length == 0) continue;
    std::wstring path(length + 1, L'\0');
    const UINT copied = DragQueryFileW(drop, index, path.data(), length + 1);
    if (copied == 0) continue;
    path.resize(copied);
    files.emplace_back(WideToUtf8(path.data(), path.size()));
  }
  if (files.empty()) return false;

  flutter::EncodableMap map;
  map[flutter::EncodableValue("type")] = flutter::EncodableValue("files");
  map[flutter::EncodableValue("files")] = flutter::EncodableValue(files);
  map[flutter::EncodableValue("temporary")] = flutter::EncodableValue(false);
  *payload = flutter::EncodableValue(map);
  return true;
}

bool ReadClipboardPng(flutter::EncodableValue* payload) {
  const UINT format = RegisterClipboardFormatW(L"PNG");
  if (format == 0) return false;
  HANDLE handle = GetClipboardData(format);
  if (handle == nullptr) return false;
  const SIZE_T size = GlobalSize(handle);
  if (size == 0) return false;
  const void* data = GlobalLock(handle);
  if (data == nullptr) return false;

  std::vector<uint8_t> bytes(size);
  std::memcpy(bytes.data(), data, size);
  GlobalUnlock(handle);

  flutter::EncodableMap map;
  map[flutter::EncodableValue("type")] = flutter::EncodableValue("image");
  map[flutter::EncodableValue("bytes")] = flutter::EncodableValue(bytes);
  map[flutter::EncodableValue("name")] =
      flutter::EncodableValue("clipboard.png");
  *payload = flutter::EncodableValue(map);
  return true;
}

bool ReadClipboardBitmap(flutter::EncodableValue* payload) {
  HANDLE handle = GetClipboardData(CF_DIB);
  if (handle == nullptr) return false;
  const SIZE_T size = GlobalSize(handle);
  if (size < sizeof(BITMAPINFOHEADER)) return false;
  const void* data = GlobalLock(handle);
  if (data == nullptr) return false;

  const auto* header = static_cast<const BITMAPINFOHEADER*>(data);
  if (header->biSize < sizeof(BITMAPINFOHEADER)) {
    GlobalUnlock(handle);
    return false;
  }

  size_t palette_size = 0;
  if (header->biBitCount <= 8) {
    const size_t colors = header->biClrUsed != 0
                              ? static_cast<size_t>(header->biClrUsed)
                              : (size_t{1} << header->biBitCount);
    palette_size = colors * sizeof(RGBQUAD);
  } else if (header->biCompression == BI_BITFIELDS &&
             header->biSize == sizeof(BITMAPINFOHEADER)) {
    palette_size = 3 * sizeof(DWORD);
  }
  if (static_cast<size_t>(header->biSize) + palette_size > size) {
    GlobalUnlock(handle);
    return false;
  }

  std::vector<uint8_t> bytes(sizeof(BITMAPFILEHEADER) + size);
  BITMAPFILEHEADER file_header = {};
  file_header.bfType = 0x4D42;  // "BM"
  file_header.bfSize = static_cast<DWORD>(bytes.size());
  file_header.bfOffBits = static_cast<DWORD>(
      sizeof(BITMAPFILEHEADER) + header->biSize + palette_size);
  std::memcpy(bytes.data(), &file_header, sizeof(file_header));
  std::memcpy(bytes.data() + sizeof(file_header), data, size);
  GlobalUnlock(handle);

  flutter::EncodableMap map;
  map[flutter::EncodableValue("type")] = flutter::EncodableValue("image");
  map[flutter::EncodableValue("bytes")] = flutter::EncodableValue(bytes);
  map[flutter::EncodableValue("name")] =
      flutter::EncodableValue("clipboard.bmp");
  *payload = flutter::EncodableValue(map);
  return true;
}

bool ReadClipboardText(flutter::EncodableValue* payload) {
  HANDLE handle = GetClipboardData(CF_UNICODETEXT);
  if (handle == nullptr) return false;
  const auto* text = static_cast<const wchar_t*>(GlobalLock(handle));
  if (text == nullptr) return false;
  const std::wstring value(text);
  GlobalUnlock(handle);
  if (value.empty()) return false;

  flutter::EncodableMap map;
  map[flutter::EncodableValue("type")] = flutter::EncodableValue("text");
  map[flutter::EncodableValue("text")] =
      flutter::EncodableValue(WideToUtf8(value.data(), value.size()));
  *payload = flutter::EncodableValue(map);
  return true;
}

flutter::EncodableValue ReadClipboard() {
  bool opened = false;
  for (int attempt = 0; attempt < 10; ++attempt) {
    if (OpenClipboard(nullptr)) {
      opened = true;
      break;
    }
    Sleep(10);
  }
  if (!opened) return EmptyClipboardPayload();

  flutter::EncodableValue payload;
  // Prefer real files, then PNG images, then text, then raw bitmap data. Some
  // apps (for example spreadsheet cells) put both text and a DIB on the
  // clipboard, and in that case the text is what the user meant to copy.
  const bool found = ReadClipboardFiles(&payload) ||
                     ReadClipboardPng(&payload) ||
                     ReadClipboardText(&payload) ||
                     ReadClipboardBitmap(&payload);
  CloseClipboard();
  return found ? payload : EmptyClipboardPayload();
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
        if (call.method_name() == "getClipboard") {
          result->Success(ReadClipboard());
          return;
        }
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
