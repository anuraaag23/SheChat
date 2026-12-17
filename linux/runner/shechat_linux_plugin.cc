#include "shechat_linux_plugin.h"

#include <gio/gio.h>
#include <sys/stat.h>
#include <algorithm>
#include <cctype>
#include <cstring>
#include <fstream>
#include <map>
#include <set>
#include <string>
#include <vector>

namespace {

constexpr size_t kMaxPickFileBytes = 10 * 1024 * 1024;
constexpr double kTargetCeilingHz = 240.0;

FlMethodChannel* g_media_channel = nullptr;
FlMethodChannel* g_vault_channel = nullptr;
FlMethodChannel* g_display_channel = nullptr;
FlMethodChannel* g_ble_method_channel = nullptr;
FlEventChannel* g_ble_event_channel = nullptr;
GtkWindow* g_window = nullptr;
GApplication* g_app = nullptr;
bool g_ble_listening = false;
std::string g_peer_id_hex;

std::string SanitizeFilename(const std::string& raw) {
  auto slash = raw.find_last_of("/\\");
  std::string base = (slash == std::string::npos) ? raw : raw.substr(slash + 1);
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
    clean.replace(clean.find(".."), 2, "_");
  }
  if (clean.empty() || clean == "." || clean == "..") return "file.bin";
  if (clean.size() > 96) clean = clean.substr(clean.size() - 96);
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
      "sh", "AppImage", "deb", "rpm", "run", "bin", "exe", "bat", "cmd", "apk"};
  auto dot = name.find_last_of('.');
  if (dot == std::string::npos) return false;
  std::string ext = name.substr(dot + 1);
  for (auto& c : ext) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
  return kBlocked.count(ext) > 0;
}

std::string GetMediaDirPath() {
  const char* data_dir = g_get_user_data_dir();
  g_autofree gchar* dir = g_build_filename(data_dir ? data_dir : g_get_tmp_dir(),
                                           "SheChat", "media", nullptr);
  g_mkdir_with_parents(dir, 0700);
  return std::string(dir);
}

std::string GetVaultFilePath() {
  const char* data_dir = g_get_user_data_dir();
  g_autofree gchar* dir = g_build_filename(data_dir ? data_dir : g_get_tmp_dir(),
                                           "SheChat", nullptr);
  g_mkdir_with_parents(dir, 0700);
  g_autofree gchar* f = g_build_filename(dir, ".vault_v1", nullptr);
  return std::string(f);
}

std::map<std::string, std::string> LoadLinuxVault() {
  std::map<std::string, std::string> res;
  std::ifstream ifs(GetVaultFilePath(), std::ios::binary | std::ios::ate);
  if (!ifs.is_open()) return res;
  auto sz = static_cast<size_t>(ifs.tellg());
  if (sz == 0 || sz > 32 * 1024 * 1024) return res;
  ifs.seekg(0);
  std::string raw(sz, '\0');
  ifs.read(raw.data(), static_cast<std::streamsize>(sz));
  size_t off = 0;
  auto read_u32 = [&](uint32_t& v) {
    if (off + 4 > raw.size()) return false;
    v = (static_cast<uint8_t>(raw[off]) << 24) |
        (static_cast<uint8_t>(raw[off + 1]) << 16) |
        (static_cast<uint8_t>(raw[off + 2]) << 8) |
        static_cast<uint8_t>(raw[off + 3]);
    off += 4;
    return true;
  };
  while (off < raw.size()) {
    uint32_t kl = 0, vl = 0;
    if (!read_u32(kl) || off + kl > raw.size()) break;
    std::string k = raw.substr(off, kl);
    off += kl;
    if (!read_u32(vl) || off + vl > raw.size()) break;
    std::string v = raw.substr(off, vl);
    off += vl;
    res[k] = v;
  }
  return res;
}

void SaveLinuxVault(const std::map<std::string, std::string>& map) {
  std::string raw;
  auto write_u32 = [&](uint32_t v) {
    raw.push_back(static_cast<char>((v >> 24) & 0xFF));
    raw.push_back(static_cast<char>((v >> 16) & 0xFF));
    raw.push_back(static_cast<char>((v >> 8) & 0xFF));
    raw.push_back(static_cast<char>(v & 0xFF));
  };
  for (const auto& kv : map) {
    write_u32(static_cast<uint32_t>(kv.first.size()));
    raw.append(kv.first);
    write_u32(static_cast<uint32_t>(kv.second.size()));
    raw.append(kv.second);
  }
  std::string path = GetVaultFilePath();
  std::ofstream ofs(path, std::ios::binary | std::ios::trunc);
  if (ofs.is_open()) {
    ofs.write(raw.data(), static_cast<std::streamsize>(raw.size()));
    ofs.close();
    chmod(path.c_str(), 0600);
  }
}

void VaultMethodCallCb(FlMethodChannel*, FlMethodCall* call, gpointer) {
  const gchar* method = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);
  if (g_strcmp0(method, "read") == 0 && args &&
      fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
    FlValue* kv = fl_value_lookup_string(args, "key");
    const gchar* key = kv ? fl_value_get_string(kv) : nullptr;
    auto vault = LoadLinuxVault();
    if (key && vault.count(key)) {
      g_autoptr(FlValue) res = fl_value_new_string(vault[key].c_str());
      fl_method_call_respond_success(call, res, nullptr);
    } else {
      fl_method_call_respond_success(call, nullptr, nullptr);
    }
    return;
  }
  if (g_strcmp0(method, "write") == 0 && args &&
      fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
    FlValue* kv = fl_value_lookup_string(args, "key");
    FlValue* vv = fl_value_lookup_string(args, "value");
    const gchar* key = kv ? fl_value_get_string(kv) : nullptr;
    const gchar* val = vv ? fl_value_get_string(vv) : nullptr;
    if (key && val) {
      auto vault = LoadLinuxVault();
      vault[key] = val;
      SaveLinuxVault(vault);
    }
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }
  if (g_strcmp0(method, "deleteAll") == 0) {
    std::string p = GetVaultFilePath();
    if (g_file_test(p.c_str(), G_FILE_TEST_EXISTS)) {
      std::remove(p.c_str());
    }
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }
  fl_method_call_respond_not_implemented(call, nullptr);
}

FlValue* BuildDisplayPerfMap() {
  double hz = 60.0;
  if (g_window) {
    GdkDisplay* disp = gtk_widget_get_display(GTK_WIDGET(g_window));
    GdkWindow* gdk_win = gtk_widget_get_window(GTK_WIDGET(g_window));
    if (disp && gdk_win) {
      GdkMonitor* mon = gdk_display_get_monitor_at_window(disp, gdk_win);
      if (mon) {
        int mhz = gdk_monitor_get_refresh_rate(mon);
        if (mhz > 1000) hz = static_cast<double>(mhz) / 1000.0;
      }
    }
  }
  g_autoptr(FlValue) supported = fl_value_new_list();
  fl_value_append_take(supported, fl_value_new_float(hz));
  FlValue* map = fl_value_new_map();
  fl_value_set_string_take(map, "activeHz", fl_value_new_float(hz));
  fl_value_set_string_take(map, "maxSupportedHz", fl_value_new_float(hz));
  fl_value_set_string(map, "supportedHz", supported);
  fl_value_set_string_take(map, "targetCeilingHz", fl_value_new_float(kTargetCeilingHz));
  return map;
}

std::string QueryBluezAdapterState() {
  g_autoptr(GError) err = nullptr;
  g_autoptr(GDBusProxy) proxy = g_dbus_proxy_new_for_bus_sync(
      G_BUS_TYPE_SYSTEM, G_DBUS_PROXY_FLAGS_NONE, nullptr, "org.bluez",
      "/org/bluez/hci0", "org.bluez.Adapter1", nullptr, &err);
  if (!proxy) return "unsupported";
  g_autoptr(GVariant) powered = g_dbus_proxy_get_cached_property(proxy, "Powered");
  if (!powered) return "unsupported";
  return g_variant_get_boolean(powered) ? "poweredOn" : "poweredOff";
}

void DisplayMethodCallCb(FlMethodChannel*, FlMethodCall* call, gpointer) {
  const gchar* method = fl_method_call_get_name(call);
  if (g_strcmp0(method, "getDisplayPerfInfo") == 0 ||
      g_strcmp0(method, "requestPeakRefreshRate") == 0) {
    g_autoptr(FlValue) map = BuildDisplayPerfMap();
    fl_method_call_respond_success(call, map, nullptr);
  } else {
    fl_method_call_respond_not_implemented(call, nullptr);
  }
}

void MediaMethodCallCb(FlMethodChannel*, FlMethodCall* call, gpointer) {
  const gchar* method = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);

  if (g_strcmp0(method, "getMediaDir") == 0) {
    g_autoptr(FlValue) res = fl_value_new_string(GetMediaDirPath().c_str());
    fl_method_call_respond_success(call, res, nullptr);
    return;
  }

  if (g_strcmp0(method, "pickImage") == 0 || g_strcmp0(method, "pickFile") == 0) {
    bool img = g_strcmp0(method, "pickImage") == 0;
    GtkFileChooserNative* chooser = gtk_file_chooser_native_new(
        img ? "Select Photo" : "Select File", g_window,
        GTK_FILE_CHOOSER_ACTION_OPEN, "_Open", "_Cancel");
    if (img) {
      GtkFileFilter* filter = gtk_file_filter_new();
      gtk_file_filter_set_name(filter, "Images");
      gtk_file_filter_add_mime_type(filter, "image/*");
      gtk_file_chooser_add_filter(GTK_FILE_CHOOSER(chooser), filter);
    }
    if (gtk_native_dialog_run(GTK_NATIVE_DIALOG(chooser)) != GTK_RESPONSE_ACCEPT) {
      g_object_unref(chooser);
      fl_method_call_respond_success(call, nullptr, nullptr);
      return;
    }
    g_autofree gchar* filename = gtk_file_chooser_get_filename(GTK_FILE_CHOOSER(chooser));
    g_object_unref(chooser);
    if (!filename) {
      fl_method_call_respond_success(call, nullptr, nullptr);
      return;
    }
    std::ifstream ifs(filename, std::ios::binary | std::ios::ate);
    if (!ifs.is_open()) {
      fl_method_call_respond_success(call, nullptr, nullptr);
      return;
    }
    auto sz = static_cast<size_t>(ifs.tellg());
    if (sz == 0 || sz > kMaxPickFileBytes) {
      fl_method_call_respond_error(call, "FILE_TOO_LARGE",
                                   "Selected file exceeds 10 MB transfer cap", nullptr, nullptr);
      return;
    }
    ifs.seekg(0);
    std::vector<uint8_t> bytes(sz);
    ifs.read(reinterpret_cast<char*>(bytes.data()), static_cast<std::streamsize>(sz));

    std::string safe = SanitizeFilename(filename);
    std::string mime = ResolveMimeFromName(safe);
    g_autoptr(FlValue) map = fl_value_new_map();
    fl_value_set_string_take(map, "fileName", fl_value_new_string(safe.c_str()));
    fl_value_set_string_take(map, "mimeType", fl_value_new_string(mime.c_str()));
    fl_value_set_string_take(map, "bytes", fl_value_new_uint8_list(bytes.data(), bytes.size()));
    fl_value_set_string_take(map, "path", fl_value_new_string(filename));
    fl_method_call_respond_success(call, map, nullptr);
    return;
  }

  if (g_strcmp0(method, "openFile") == 0 && args &&
      fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
    FlValue* pv = fl_value_lookup_string(args, "path");
    FlValue* nv = fl_value_lookup_string(args, "fileName");
    FlValue* ev = fl_value_lookup_string(args, "allowExecutable");
    const gchar* path = pv ? fl_value_get_string(pv) : nullptr;
    const gchar* fname = nv ? fl_value_get_string(nv) : nullptr;
    bool allow_exec = ev && fl_value_get_bool(ev);
    if (!path || !g_file_test(path, G_FILE_TEST_EXISTS)) {
      g_autoptr(FlValue) res = fl_value_new_string("NOT_FOUND");
      fl_method_call_respond_success(call, res, nullptr);
      return;
    }
    std::string eff = fname ? fname : path;
    if (!allow_exec && IsDangerousExtension(eff)) {
      g_autoptr(FlValue) res = fl_value_new_string("BLOCKED_EXECUTABLE");
      fl_method_call_respond_success(call, res, nullptr);
      return;
    }
    g_autofree gchar* uri = g_filename_to_uri(path, nullptr, nullptr);
    gboolean ok = uri && gtk_show_uri_on_window(g_window, uri, GDK_CURRENT_TIME, nullptr);
    g_autoptr(FlValue) res = fl_value_new_string(ok ? "OK" : "ERROR");
    fl_method_call_respond_success(call, res, nullptr);
    return;
  }

  if (g_strcmp0(method, "saveToDownloads") == 0 && args &&
      fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
    FlValue* pv = fl_value_lookup_string(args, "path");
    FlValue* nv = fl_value_lookup_string(args, "fileName");
    const gchar* path = pv ? fl_value_get_string(pv) : nullptr;
    const gchar* fname = nv ? fl_value_get_string(nv) : nullptr;
    if (!path || !g_file_test(path, G_FILE_TEST_EXISTS)) {
      fl_method_call_respond_success(call, nullptr, nullptr);
      return;
    }
    const char* dl = g_get_user_special_dir(G_USER_DIRECTORY_DOWNLOAD);
    std::string safe = SanitizeFilename(fname ? fname : path);
    g_autofree gchar* dst = g_build_filename(dl ? dl : GetMediaDirPath().c_str(), safe.c_str(), nullptr);
    std::ifstream src_s(path, std::ios::binary);
    std::ofstream dst_s(dst, std::ios::binary);
    if (src_s.is_open() && dst_s.is_open()) {
      dst_s << src_s.rdbuf();
      g_autoptr(FlValue) res = fl_value_new_string(dst);
      fl_method_call_respond_success(call, res, nullptr);
    } else {
      fl_method_call_respond_success(call, nullptr, nullptr);
    }
    return;
  }

  if (g_strcmp0(method, "showMessageNotification") == 0 && args &&
      fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
    FlValue* tv = fl_value_lookup_string(args, "title");
    FlValue* bv = fl_value_lookup_string(args, "body");
    const gchar* title = tv ? fl_value_get_string(tv) : "SheChat";
    const gchar* body = bv ? fl_value_get_string(bv) : "New message";
    gboolean ok = FALSE;
    if (g_app) {
      g_autoptr(GNotification) n = g_notification_new(title);
      g_notification_set_body(n, body);
      g_application_send_notification(g_app, "shechat-msg", n);
      ok = TRUE;
    }
    g_autoptr(FlValue) res = fl_value_new_bool(ok);
    fl_method_call_respond_success(call, res, nullptr);
    return;
  }

  if (g_strcmp0(method, "getInitialNotificationRoom") == 0 ||
      g_strcmp0(method, "scanQr") == 0 ||
      g_strcmp0(method, "stopVoiceRecord") == 0 ||
      g_strcmp0(method, "stopAudio") == 0) {
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }
  if (g_strcmp0(method, "startVoiceRecord") == 0 || g_strcmp0(method, "playAudio") == 0) {
    g_autoptr(FlValue) res = fl_value_new_bool(FALSE);
    fl_method_call_respond_success(call, res, nullptr);
    return;
  }
  fl_method_call_respond_not_implemented(call, nullptr);
}

void BleMethodCallCb(FlMethodChannel*, FlMethodCall* call, gpointer) {
  const gchar* method = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);
  if (g_strcmp0(method, "startMesh") == 0) {
    std::string st = QueryBluezAdapterState();
    if (g_ble_listening && g_ble_event_channel) {
      g_autoptr(FlValue) ev = fl_value_new_map();
      fl_value_set_string_take(ev, "type", fl_value_new_string("adapterState"));
      fl_value_set_string_take(ev, "state", fl_value_new_string(st.c_str()));
      fl_event_channel_send(g_ble_event_channel, ev, nullptr, nullptr);
    }
    g_autoptr(FlValue) res = fl_value_new_string(st.c_str());
    fl_method_call_respond_success(call, res, nullptr);
    return;
  }
  if (g_strcmp0(method, "stopMesh") == 0 || g_strcmp0(method, "broadcastPacket") == 0) {
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }
  if (g_strcmp0(method, "configureBle") == 0) {
    if (args && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* pv = fl_value_lookup_string(args, "peerIdHex");
      if (pv && fl_value_get_string(pv)) g_peer_id_hex = fl_value_get_string(pv);
    }
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }
  if (g_strcmp0(method, "sendPacketToPeer") == 0) {
    g_autoptr(FlValue) res = fl_value_new_bool(FALSE);
    fl_method_call_respond_success(call, res, nullptr);
    return;
  }
  fl_method_call_respond_not_implemented(call, nullptr);
}

FlMethodErrorResponse* BleListenCb(FlEventChannel*, FlValue*, gpointer) {
  g_ble_listening = true;
  return nullptr;
}

FlMethodErrorResponse* BleCancelCb(FlEventChannel*, FlValue*, gpointer) {
  g_ble_listening = false;
  return nullptr;
}

}  // namespace

void shechat_register_linux_channels(FlView* view, GtkWindow* window,
                                     GApplication* app) {
  g_window = window;
  g_app = app;
  FlBinaryMessenger* messenger =
      fl_engine_get_binary_messenger(fl_view_get_engine(view));
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();

  g_display_channel = fl_method_channel_new(
      messenger, "com.shechat.app/display_perf", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(g_display_channel, DisplayMethodCallCb,
                                            nullptr, nullptr);

  g_media_channel = fl_method_channel_new(
      messenger, "com.shechat.app/media_qr", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(g_media_channel, MediaMethodCallCb,
                                            nullptr, nullptr);

  g_vault_channel = fl_method_channel_new(
      messenger, "com.shechat.app/vault_store", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(g_vault_channel, VaultMethodCallCb,
                                            nullptr, nullptr);

  g_ble_method_channel = fl_method_channel_new(
      messenger, "com.shechat.app/ble_mesh", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(g_ble_method_channel, BleMethodCallCb,
                                            nullptr, nullptr);

  g_ble_event_channel = fl_event_channel_new(
      messenger, "com.shechat.app/ble_mesh_events", FL_METHOD_CODEC(codec));
  fl_event_channel_set_stream_handlers(g_ble_event_channel, BleListenCb,
                                       BleCancelCb, nullptr, nullptr);
}

void shechat_dispose_linux_channels() {
  g_clear_object(&g_media_channel);
  g_clear_object(&g_vault_channel);
  g_clear_object(&g_display_channel);
  g_clear_object(&g_ble_method_channel);
  g_clear_object(&g_ble_event_channel);
  g_window = nullptr;
  g_app = nullptr;
}
