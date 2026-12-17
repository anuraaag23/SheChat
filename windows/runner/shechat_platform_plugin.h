#pragma once

#include <flutter/binary_messenger.h>
#include <flutter/event_channel.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <windows.h>

#include <deque>
#include <memory>
#include <mutex>
#include <string>

#include "win_ble_bridge.h"

namespace shechat {

class SheChatPlatformPlugin {
 public:
  static constexpr UINT kTrayCallbackMessage = WM_USER + 401;
  static constexpr UINT kBleEventMessage = WM_USER + 402;

  SheChatPlatformPlugin(HWND hwnd, flutter::BinaryMessenger* messenger);
  ~SheChatPlatformPlugin();

  bool HandleWindowMessage(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam);

 private:
  void SetupChannels(flutter::BinaryMessenger* messenger);
  void EmitBleEvent(const flutter::EncodableMap& map);
  void DrainBleEvents();
  void EnsureTrayIcon();
  void RemoveTrayIcon();

  HWND hwnd_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> media_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> vault_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> display_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> ble_method_channel_;
  std::unique_ptr<flutter::EventChannel<flutter::EncodableValue>> ble_event_channel_;
  std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> ble_sink_;
  std::mutex sink_mutex_;
  std::deque<flutter::EncodableMap> pending_ble_events_;

  std::unique_ptr<WinBleBridge> ble_bridge_;
  bool tray_added_ = false;
  std::string last_notif_room_;
};

}  // namespace shechat
