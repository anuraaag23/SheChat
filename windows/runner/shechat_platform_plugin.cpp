#include "shechat_platform_plugin.h"

#include <commdlg.h>
#include <dpapi.h>
#include <flutter/event_stream_handler_functions.h>
#include <shellapi.h>
#include <shlobj.h>

#include <algorithm>
#include <cctype>
#include <filesystem>
#include <fstream>
#include <map>
#include <set>
#include <vector>

#include "resource.h"

namespace fs = std::filesystem;

namespace shechat {

namespace {

constexpr size_t kMaxPickFileBytes = 10 * 1024 * 1024;
constexpr double kTargetCeilingHz = 240.0;

std::string WideToUtf8(const std::wstring& w) {
  if (w.empty()) return {};
  int len = WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()),
                                nullptr, 0, nullptr, nullptr);
  std::string out(len, '\0');
  WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()),
                      out.data(), len, nullptr, nullptr);
  return out;
}

std::wstring Utf8ToWide(const std::string& s) {
  if (s.empty()) return {};
  int len = MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0);
  std::wstring out(len, L'\0');
  MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), out.data(), len);
  return out;
}

std::string SanitizeFilename(const std::string& raw) {
  std::string base = WideToUtf8(fs::path(Utf8ToWide(raw)).filename().wstring());
  std::string clean;
  clean.reserve(base.size());
  for (unsigned char ch : base) {
    if (std::isalnum(ch) || ch == '.' || ch == '-' || ch == '_' || ch == ' ') {
      clean.push_back(static_cast<char>(ch));
    } else {
      clean.push_back('_');
    }
  }
  while (clean.find("..") != std::string::npos) {
    auto pos = clean.find("..");
    clean.replace(pos, 2, "_");
  }
  if (clean.empty() || clean == "." || clean == "..") {
    return "file.bin";
  }
  if (clean.size() > 96) {
    clean = clean.substr(clean.size() - 96);
  }
  return clean;
}

std::string ResolveMimeFromName(const std::string& name) {
  auto dot = name.find_last_of('.');
  if (dot == std::string::npos) return "application/octet-stream";
  std::string ext = name.substr(dot + 1);
  for (auto& c : ext) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
  if (ext == "jpg" || ext == "jpeg") return "image/jpeg";
  if (ext == "png") return "image/png";
  if (ext == "webp") return "image/webp";
  if (ext == "gif") return "image/gif";
  if (ext == "pdf") return "application/pdf";
  if (ext == "txt" || ext == "log") return "text/plain";
  if (ext == "json") return "application/json";
  if (ext == "csv") return "text/csv";
  if (ext == "md") return "text/markdown";
  if (ext == "m4a") return "audio/mp4";
  if (ext == "mp3") return "audio/mpeg";
  if (ext == "wav") return "audio/wav";
  if (ext == "zip") return "application/zip";
  return "application/octet-stream";
}

bool IsDangerousExtension(const std::string& name) {
  static const std::set<std::string> kBlocked = {
      "exe", "bat", "cmd", "ps1", "msi", "vbs", "js", "scr", "com", "apk", "sh"};
  auto dot = name.find_last_of('.');
  if (dot == std::string::npos) return false;
  std::string ext = name.substr(dot + 1);
  for (auto& c : ext) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
  return kBlocked.count(ext) > 0;
}

flutter::EncodableMap ReadDisplayPerfMap() {
  DEVMODEW cur{};
  cur.dmSize = sizeof(cur);
  double active_hz = 60.0;
  if (EnumDisplaySettingsW(nullptr, ENUM_CURRENT_SETTINGS, &cur) &&
      cur.dmDisplayFrequency > 1) {
    active_hz = static_cast<double>(cur.dmDisplayFrequency);
  }

  std::set<double> freqs;
  freqs.insert(active_hz);
  DEVMODEW dm{};
  dm.dmSize = sizeof(dm);
  for (DWORD idx = 0; EnumDisplaySettingsW(nullptr, idx, &dm); ++idx) {
    if (dm.dmDisplayFrequency > 1) {
      freqs.insert(static_cast<double>(dm.dmDisplayFrequency));
    }
  }
  double max_hz = active_hz;
  flutter::EncodableList supported;
  for (double hz : freqs) {
    supported.push_back(flutter::EncodableValue(hz));
    if (hz <= kTargetCeilingHz + 1.0 && hz > max_hz) {
      max_hz = hz;
    }
  }

  flutter::EncodableMap map;
  map[flutter::EncodableValue("activeHz")] = flutter::EncodableValue(active_hz);
  map[flutter::EncodableValue("maxSupportedHz")] = flutter::EncodableValue(max_hz);
  map[flutter::EncodableValue("supportedHz")] = flutter::EncodableValue(supported);
  map[flutter::EncodableValue("targetCeilingHz")] = flutter::EncodableValue(kTargetCeilingHz);
  return map;
}

fs::path GetSheChatMediaDir() {
  PWSTR local_app_data = nullptr;
  fs::path base;
  if (SUCCEEDED(SHGetKnownFolderPath(FOLDERID_LocalAppData, 0, nullptr, &local_app_data)) &&
      local_app_data != nullptr) {
    base = fs::path(local_app_data) / L"SheChat" / L"media";
    CoTaskMemFree(local_app_data);
  } else {
    base = fs::temp_directory_path() / L"SheChat" / L"media";
  }
  std::error_code ec;
  fs::create_directories(base, ec);
  return base;
}

bool PickWin32File(HWND hwnd, bool images_only, flutter::EncodableMap& out,
                   bool& too_large);

fs::path GetVaultDpapiPath() {
  return GetSheChatMediaDir().parent_path() / L"vault.dpapi";
}

bool DpapiProtect(const std::string& plain, std::vector<uint8_t>& out) {
  DATA_BLOB in_blob{};
  in_blob.pbData = reinterpret_cast<BYTE*>(const_cast<char*>(plain.data()));
  in_blob.cbData = static_cast<DWORD>(plain.size());
  static const char kEntropy[] = "SheChat-DPAPI-Vault-v1";
  DATA_BLOB entropy{};
  entropy.pbData = reinterpret_cast<BYTE*>(const_cast<char*>(kEntropy));
  entropy.cbData = static_cast<DWORD>(sizeof(kEntropy) - 1);
  DATA_BLOB out_blob{};
  if (!CryptProtectData(&in_blob, L"SheChat", &entropy, nullptr, nullptr,
                        CRYPTPROTECT_UI_FORBIDDEN, &out_blob)) {
    return false;
  }
  out.assign(out_blob.pbData, out_blob.pbData + out_blob.cbData);
  LocalFree(out_blob.pbData);
  return true;
}

bool DpapiUnprotect(const std::vector<uint8_t>& cipher, std::string& plain) {
  if (cipher.empty()) return false;
  DATA_BLOB in_blob{};
  in_blob.pbData = const_cast<BYTE*>(cipher.data());
  in_blob.cbData = static_cast<DWORD>(cipher.size());
  static const char kEntropy[] = "SheChat-DPAPI-Vault-v1";
  DATA_BLOB entropy{};
  entropy.pbData = reinterpret_cast<BYTE*>(const_cast<char*>(kEntropy));
  entropy.cbData = static_cast<DWORD>(sizeof(kEntropy) - 1);
  DATA_BLOB out_blob{};
  if (!CryptUnprotectData(&in_blob, nullptr, &entropy, nullptr, nullptr,
                          CRYPTPROTECT_UI_FORBIDDEN, &out_blob)) {
    return false;
  }
  plain.assign(reinterpret_cast<const char*>(out_blob.pbData), out_blob.cbData);
  SecureZeroMemory(out_blob.pbData, out_blob.cbData);
  LocalFree(out_blob.pbData);
  return true;
}

// Length-prefixed binary map serialization (`[u32 keyLen][key][u32 valLen][val]`)
// sealed inside DPAPI. Avoids brittle string escaping.
std::map<std::string, std::string> LoadDpapiVault() {
  std::map<std::string, std::string> res;
  std::ifstream ifs(GetVaultDpapiPath(), std::ios::binary | std::ios::ate);
  if (!ifs.is_open()) return res;
  auto sz = static_cast<size_t>(ifs.tellg());
  if (sz == 0 || sz > 32 * 1024 * 1024) return res;
  ifs.seekg(0);
  std::vector<uint8_t> cipher(sz);
  ifs.read(reinterpret_cast<char*>(cipher.data()), static_cast<std::streamsize>(sz));
  std::string plain;
  if (!DpapiUnprotect(cipher, plain)) return res;

  size_t off = 0;
  auto read_u32 = [&](uint32_t& v) {
    if (off + 4 > plain.size()) return false;
    v = (static_cast<uint8_t>(plain[off]) << 24) |
        (static_cast<uint8_t>(plain[off + 1]) << 16) |
        (static_cast<uint8_t>(plain[off + 2]) << 8) |
        static_cast<uint8_t>(plain[off + 3]);
    off += 4;
    return true;
  };
  while (off < plain.size()) {
    uint32_t kl = 0, vl = 0;
    if (!read_u32(kl) || off + kl > plain.size()) break;
    std::string k = plain.substr(off, kl);
    off += kl;
    if (!read_u32(vl) || off + vl > plain.size()) break;
    std::string v = plain.substr(off, vl);
    off += vl;
    res[k] = v;
  }
  return res;
}

void SaveDpapiVault(const std::map<std::string, std::string>& map) {
  std::string plain;
  auto write_u32 = [&](uint32_t v) {
    plain.push_back(static_cast<char>((v >> 24) & 0xFF));
    plain.push_back(static_cast<char>((v >> 16) & 0xFF));
    plain.push_back(static_cast<char>((v >> 8) & 0xFF));
    plain.push_back(static_cast<char>(v & 0xFF));
  };
  for (const auto& kv : map) {
    write_u32(static_cast<uint32_t>(kv.first.size()));
    plain.append(kv.first);
    write_u32(static_cast<uint32_t>(kv.second.size()));
    plain.append(kv.second);
  }
  std::vector<uint8_t> cipher;
  if (!DpapiProtect(plain, cipher)) return;
  auto path = GetVaultDpapiPath();
  std::error_code ec;
  fs::create_directories(path.parent_path(), ec);
  std::ofstream ofs(path, std::ios::binary | std::ios::trunc);
  if (ofs.is_open() && !cipher.empty()) {
    ofs.write(reinterpret_cast<const char*>(cipher.data()),
              static_cast<std::streamsize>(cipher.size()));
  }
}

void WipeDpapiVault() {
  auto path = GetVaultDpapiPath();
  std::error_code ec;
  if (fs::exists(path, ec)) {
    auto sz = fs::file_size(path, ec);
    if (!ec && sz > 0 && sz < 32 * 1024 * 1024) {
      std::ofstream ofs(path, std::ios::binary | std::ios::in | std::ios::out);
      if (ofs.is_open()) {
        std::vector<char> zeros(static_cast<size_t>(sz), 0);
        ofs.write(zeros.data(), static_cast<std::streamsize>(zeros.size()));
        ofs.flush();
      }
    }
    fs::remove(path, ec);
  }
}

bool PickWin32File(HWND hwnd, bool images_only, flutter::EncodableMap& out,
                   bool& too_large) {
  too_large = false;
  wchar_t file_buf[MAX_PATH] = {};
  OPENFILENAMEW ofn{};
  ofn.lStructSize = sizeof(ofn);
  ofn.hwndOwner = hwnd;
  ofn.lpstrFile = file_buf;
  ofn.nMaxFile = MAX_PATH;
  ofn.lpstrFilter = images_only
                        ? L"Images (*.jpg;*.jpeg;*.png;*.webp;*.gif)\0*.jpg;*.jpeg;*.png;*.webp;*.gif\0All Files\0*.*\0"
                        : L"All Files (*.*)\0*.*\0";
  ofn.nFilterIndex = 1;
  ofn.Flags = OFN_PATHMUSTEXIST | OFN_FILEMUSTEXIST | OFN_NOCHANGEDIR;
  if (!GetOpenFileNameW(&ofn)) return false;

  fs::path src(file_buf);
  std::error_code ec;
  auto size = fs::file_size(src, ec);
  if (ec || size == 0 || size > kMaxPickFileBytes) {
    too_large = (!ec && size > kMaxPickFileBytes);
    return false;
  }

  std::ifstream ifs(src, std::ios::binary);
  if (!ifs.is_open()) return false;
  std::vector<uint8_t> bytes(static_cast<size_t>(size));
  ifs.read(reinterpret_cast<char*>(bytes.data()), static_cast<std::streamsize>(size));

  std::string file_name = SanitizeFilename(WideToUtf8(src.filename().wstring()));
  std::string mime = ResolveMimeFromName(file_name);
  out[flutter::EncodableValue("fileName")] = flutter::EncodableValue(file_name);
  out[flutter::EncodableValue("mimeType")] = flutter::EncodableValue(mime);
  out[flutter::EncodableValue("bytes")] = flutter::EncodableValue(bytes);
  out[flutter::EncodableValue("path")] = flutter::EncodableValue(WideToUtf8(src.wstring()));
  return true;
}

}  // namespace

SheChatPlatformPlugin::SheChatPlatformPlugin(HWND hwnd, flutter::BinaryMessenger* messenger)
    : hwnd_(hwnd) {
  BleCallbacks callbacks;
  callbacks.on_adapter_state = [this](const std::string& state) {
    flutter::EncodableMap m;
    m[flutter::EncodableValue("type")] = flutter::EncodableValue("adapterState");
    m[flutter::EncodableValue("state")] = flutter::EncodableValue(state);
    EmitBleEvent(m);
  };
  callbacks.on_peer_connected = [this](const std::string& addr, int rssi) {
    flutter::EncodableMap m;
    m[flutter::EncodableValue("type")] = flutter::EncodableValue("peerConnected");
    m[flutter::EncodableValue("address")] = flutter::EncodableValue(addr);
    m[flutter::EncodableValue("rssi")] = flutter::EncodableValue(rssi);
    EmitBleEvent(m);
  };
  callbacks.on_peer_disconnected = [this](const std::string& addr) {
    flutter::EncodableMap m;
    m[flutter::EncodableValue("type")] = flutter::EncodableValue("peerDisconnected");
    m[flutter::EncodableValue("address")] = flutter::EncodableValue(addr);
    EmitBleEvent(m);
  };
  callbacks.on_packet = [this](const std::string& addr, std::vector<uint8_t> data) {
    flutter::EncodableMap m;
    m[flutter::EncodableValue("type")] = flutter::EncodableValue("packet");
    m[flutter::EncodableValue("address")] = flutter::EncodableValue(addr);
    m[flutter::EncodableValue("data")] = flutter::EncodableValue(data);
    EmitBleEvent(m);
  };
  ble_bridge_ = std::make_unique<WinBleBridge>(std::move(callbacks));
  SetupChannels(messenger);
}

SheChatPlatformPlugin::~SheChatPlatformPlugin() {
  ble_bridge_.reset();
  RemoveTrayIcon();
}

void SheChatPlatformPlugin::SetupChannels(flutter::BinaryMessenger* messenger) {
  const auto& codec = flutter::StandardMethodCodec::GetInstance();

  display_channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "com.shechat.app/display_perf", &codec);
  display_channel_->SetMethodCallHandler(
      [](const flutter::MethodCall<flutter::EncodableValue>& call,
         std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
        if (call.method_name() == "getDisplayPerfInfo" ||
            call.method_name() == "requestPeakRefreshRate") {
          result->Success(flutter::EncodableValue(ReadDisplayPerfMap()));
        } else {
          result->NotImplemented();
        }
      });

  vault_channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "com.shechat.app/vault_store", &codec);
  vault_channel_->SetMethodCallHandler(
      [](const flutter::MethodCall<flutter::EncodableValue>& call,
         std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
        const auto& m = call.method_name();
        const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
        if (m == "read") {
          std::string key;
          if (args) {
            if (auto it = args->find(flutter::EncodableValue("key")); it != args->end()) {
              if (auto* s = std::get_if<std::string>(&it->second)) key = *s;
            }
          }
          auto vault = LoadDpapiVault();
          auto found = vault.find(key);
          if (found != vault.end()) {
            result->Success(flutter::EncodableValue(found->second));
          } else {
            result->Success(flutter::EncodableValue());
          }
          return;
        }
        if (m == "write") {
          std::string key, val;
          if (args) {
            if (auto it = args->find(flutter::EncodableValue("key")); it != args->end()) {
              if (auto* s = std::get_if<std::string>(&it->second)) key = *s;
            }
            if (auto it = args->find(flutter::EncodableValue("value")); it != args->end()) {
              if (auto* s = std::get_if<std::string>(&it->second)) val = *s;
            }
          }
          if (!key.empty()) {
            auto vault = LoadDpapiVault();
            vault[key] = val;
            SaveDpapiVault(vault);
          }
          result->Success(flutter::EncodableValue());
          return;
        }
        if (m == "deleteAll") {
          WipeDpapiVault();
          result->Success(flutter::EncodableValue());
          return;
        }
        result->NotImplemented();
      });

  media_channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "com.shechat.app/media_qr", &codec);
  media_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
        const auto& method = call.method_name();
        const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());

        if (method == "getMediaDir") {
          result->Success(flutter::EncodableValue(WideToUtf8(GetSheChatMediaDir().wstring())));
          return;
        }
        if (method == "pickImage" || method == "pickFile") {
          flutter::EncodableMap picked;
          bool too_large = false;
          if (PickWin32File(hwnd_, method == "pickImage", picked, too_large)) {
            result->Success(flutter::EncodableValue(picked));
          } else if (too_large) {
            result->Error("FILE_TOO_LARGE", "Selected file exceeds 10 MB transfer cap");
          } else {
            result->Success(flutter::EncodableValue());
          }
          return;
        }
        if (method == "openFile") {
          if (!args) {
            result->Success(flutter::EncodableValue("NOT_FOUND"));
            return;
          }
          std::string path, file_name;
          bool allow_exec = false;
          if (auto it = args->find(flutter::EncodableValue("path")); it != args->end()) {
            if (auto* s = std::get_if<std::string>(&it->second)) path = *s;
          }
          if (auto it = args->find(flutter::EncodableValue("fileName")); it != args->end()) {
            if (auto* s = std::get_if<std::string>(&it->second)) file_name = *s;
          }
          if (auto it = args->find(flutter::EncodableValue("allowExecutable")); it != args->end()) {
            if (auto* b = std::get_if<bool>(&it->second)) allow_exec = *b;
          }
          fs::path p(Utf8ToWide(path));
          std::error_code ec;
          if (path.empty() || !fs::exists(p, ec)) {
            result->Success(flutter::EncodableValue("NOT_FOUND"));
            return;
          }
          std::string eff_name = file_name.empty() ? WideToUtf8(p.filename().wstring()) : file_name;
          if (!allow_exec && IsDangerousExtension(eff_name)) {
            result->Success(flutter::EncodableValue("BLOCKED_EXECUTABLE"));
            return;
          }
          auto rc = reinterpret_cast<INT_PTR>(
              ShellExecuteW(hwnd_, L"open", p.c_str(), nullptr, nullptr, SW_SHOWNORMAL));
          result->Success(flutter::EncodableValue(rc > 32 ? "OK" : "ERROR"));
          return;
        }
        if (method == "saveToDownloads") {
          if (!args) {
            result->Success(flutter::EncodableValue());
            return;
          }
          std::string path, file_name;
          if (auto it = args->find(flutter::EncodableValue("path")); it != args->end()) {
            if (auto* s = std::get_if<std::string>(&it->second)) path = *s;
          }
          if (auto it = args->find(flutter::EncodableValue("fileName")); it != args->end()) {
            if (auto* s = std::get_if<std::string>(&it->second)) file_name = *s;
          }
          fs::path src(Utf8ToWide(path));
          std::error_code ec;
          if (path.empty() || !fs::exists(src, ec)) {
            result->Success(flutter::EncodableValue());
            return;
          }
          PWSTR dl = nullptr;
          fs::path dl_dir = GetSheChatMediaDir();
          if (SUCCEEDED(SHGetKnownFolderPath(FOLDERID_Downloads, 0, nullptr, &dl)) && dl) {
            dl_dir = fs::path(dl);
            CoTaskMemFree(dl);
          }
          std::string safe = SanitizeFilename(
              file_name.empty() ? WideToUtf8(src.filename().wstring()) : file_name);
          fs::path dst = dl_dir / Utf8ToWide(safe);
          fs::copy_file(src, dst, fs::copy_options::overwrite_existing, ec);
          result->Success(ec ? flutter::EncodableValue()
                             : flutter::EncodableValue(WideToUtf8(dst.wstring())));
          return;
        }
        if (method == "showMessageNotification") {
          std::string title = "SheChat", body = "New message", room_id = "#mesh";
          if (args) {
            if (auto it = args->find(flutter::EncodableValue("title")); it != args->end()) {
              if (auto* s = std::get_if<std::string>(&it->second)) title = *s;
            }
            if (auto it = args->find(flutter::EncodableValue("body")); it != args->end()) {
              if (auto* s = std::get_if<std::string>(&it->second)) body = *s;
            }
            if (auto it = args->find(flutter::EncodableValue("roomId")); it != args->end()) {
              if (auto* s = std::get_if<std::string>(&it->second)) room_id = *s;
            }
          }
          last_notif_room_ = room_id;
          EnsureTrayIcon();
          NOTIFYICONDATAW nid{};
          nid.cbSize = sizeof(nid);
          nid.hWnd = hwnd_;
          nid.uID = 101;
          nid.uFlags = NIF_INFO;
          nid.dwInfoFlags = NIIF_USER | NIIF_LARGE_ICON;
          nid.hBalloonIcon = LoadIconW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON));
          std::wstring wt = Utf8ToWide(title);
          std::wstring wb = Utf8ToWide(body);
          wcsncpy_s(nid.szInfoTitle, wt.c_str(), _TRUNCATE);
          wcsncpy_s(nid.szInfo, wb.c_str(), _TRUNCATE);
          BOOL ok = Shell_NotifyIconW(NIM_MODIFY, &nid);
          result->Success(flutter::EncodableValue(ok == TRUE));
          return;
        }
        if (method == "getInitialNotificationRoom") {
          result->Success(flutter::EncodableValue());
          return;
        }
        if (method == "scanQr" || method == "startVoiceRecord" ||
            method == "playAudio") {
          result->Success(method == "scanQr" ? flutter::EncodableValue()
                                           : flutter::EncodableValue(false));
          return;
        }
        if (method == "stopVoiceRecord") {
          result->Success(flutter::EncodableValue());
          return;
        }
        if (method == "stopAudio") {
          result->Success(flutter::EncodableValue());
          return;
        }
        result->NotImplemented();
      });

  ble_method_channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "com.shechat.app/ble_mesh", &codec);
  ble_method_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
        const auto& method = call.method_name();
        const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());

        if (method == "startMesh") {
          auto st = ble_bridge_->StartMesh();
          result->Success(flutter::EncodableValue(st));
          return;
        }
        if (method == "stopMesh") {
          ble_bridge_->StopMesh();
          result->Success(flutter::EncodableValue());
          return;
        }
        if (method == "configureBle") {
          std::string peer_hex, power_mode;
          if (args) {
            if (auto it = args->find(flutter::EncodableValue("peerIdHex")); it != args->end()) {
              if (auto* s = std::get_if<std::string>(&it->second)) peer_hex = *s;
            }
            if (auto it = args->find(flutter::EncodableValue("powerMode")); it != args->end()) {
              if (auto* s = std::get_if<std::string>(&it->second)) power_mode = *s;
            }
          }
          ble_bridge_->Configure(peer_hex, power_mode);
          result->Success(flutter::EncodableValue());
          return;
        }
        if (method == "broadcastPacket") {
          std::vector<uint8_t> data;
          std::string exclude;
          if (args) {
            if (auto it = args->find(flutter::EncodableValue("data")); it != args->end()) {
              if (auto* v = std::get_if<std::vector<uint8_t>>(&it->second)) data = *v;
            }
            if (auto it = args->find(flutter::EncodableValue("excludeAddress")); it != args->end()) {
              if (auto* s = std::get_if<std::string>(&it->second)) exclude = *s;
            }
          }
          ble_bridge_->BroadcastPacket(data, exclude);
          result->Success(flutter::EncodableValue());
          return;
        }
        if (method == "sendPacketToPeer") {
          std::string addr;
          std::vector<uint8_t> data;
          if (args) {
            if (auto it = args->find(flutter::EncodableValue("address")); it != args->end()) {
              if (auto* s = std::get_if<std::string>(&it->second)) addr = *s;
            }
            if (auto it = args->find(flutter::EncodableValue("data")); it != args->end()) {
              if (auto* v = std::get_if<std::vector<uint8_t>>(&it->second)) data = *v;
            }
          }
          result->Success(flutter::EncodableValue(ble_bridge_->SendPacketToPeer(addr, data)));
          return;
        }
        result->NotImplemented();
      });

  ble_event_channel_ = std::make_unique<flutter::EventChannel<flutter::EncodableValue>>(
      messenger, "com.shechat.app/ble_mesh_events", &codec);
  auto handler = std::make_unique<flutter::StreamHandlerFunctions<flutter::EncodableValue>>(
      [this](const flutter::EncodableValue*,
             std::unique_ptr<flutter::EventSink<flutter::EncodableValue>>&& events)
          -> std::unique_ptr<flutter::StreamHandlerError<flutter::EncodableValue>> {
        std::lock_guard<std::mutex> lk(sink_mutex_);
        ble_sink_ = std::move(events);
        return nullptr;
      },
      [this](const flutter::EncodableValue*)
          -> std::unique_ptr<flutter::StreamHandlerError<flutter::EncodableValue>> {
        std::lock_guard<std::mutex> lk(sink_mutex_);
        ble_sink_.reset();
        return nullptr;
      });
  ble_event_channel_->SetStreamHandler(std::move(handler));
}

void SheChatPlatformPlugin::EmitBleEvent(const flutter::EncodableMap& map) {
  {
    std::lock_guard<std::mutex> lk(sink_mutex_);
    if (!ble_sink_) return;
    pending_ble_events_.push_back(map);
  }
  if (hwnd_) {
    PostMessageW(hwnd_, kBleEventMessage, 0, 0);
  }
}

void SheChatPlatformPlugin::DrainBleEvents() {
  std::deque<flutter::EncodableMap> local;
  {
    std::lock_guard<std::mutex> lk(sink_mutex_);
    if (!ble_sink_) {
      pending_ble_events_.clear();
      return;
    }
    local.swap(pending_ble_events_);
    for (const auto& m : local) {
      ble_sink_->Success(flutter::EncodableValue(m));
    }
  }
}

void SheChatPlatformPlugin::EnsureTrayIcon() {
  if (tray_added_) return;
  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(nid);
  nid.hWnd = hwnd_;
  nid.uID = 101;
  nid.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
  nid.uCallbackMessage = kTrayCallbackMessage;
  nid.hIcon = LoadIconW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON));
  wcsncpy_s(nid.szTip, L"SheChat", _TRUNCATE);
  tray_added_ = Shell_NotifyIconW(NIM_ADD, &nid) == TRUE;
}

void SheChatPlatformPlugin::RemoveTrayIcon() {
  if (!tray_added_) return;
  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(nid);
  nid.hWnd = hwnd_;
  nid.uID = 101;
  Shell_NotifyIconW(NIM_DELETE, &nid);
  tray_added_ = false;
}

bool SheChatPlatformPlugin::HandleWindowMessage(HWND hwnd, UINT message, WPARAM wparam,
                                                LPARAM lparam) {
  if (message == kBleEventMessage) {
    DrainBleEvents();
    return true;
  }
  if (message == kTrayCallbackMessage &&
      (lparam == WM_LBUTTONUP || lparam == NIN_BALLOONUSERCLICK)) {
    ShowWindow(hwnd, SW_RESTORE);
    SetForegroundWindow(hwnd);
    if (!last_notif_room_.empty() && media_channel_) {
      media_channel_->InvokeMethod(
          "onNotificationOpened",
          std::make_unique<flutter::EncodableValue>(last_notif_room_));
    }
    return true;
  }
  return false;
}

}  // namespace shechat
