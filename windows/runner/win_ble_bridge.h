#pragma once

#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <vector>

namespace shechat {

struct BleCallbacks {
  std::function<void(const std::string& state)> on_adapter_state;
  std::function<void(const std::string& address, int rssi)> on_peer_connected;
  std::function<void(const std::string& address)> on_peer_disconnected;
  std::function<void(const std::string& address, std::vector<uint8_t> data)> on_packet;
};

class WinBleBridge {
 public:
  explicit WinBleBridge(BleCallbacks callbacks);
  ~WinBleBridge();

  std::string StartMesh();
  void StopMesh();
  void Configure(const std::string& peer_id_hex, const std::string& power_mode);
  void BroadcastPacket(const std::vector<uint8_t>& data, const std::string& exclude_address);
  bool SendPacketToPeer(const std::string& address, const std::vector<uint8_t>& data);

 private:
  class Impl;
  std::unique_ptr<Impl> impl_;
};

}  // namespace shechat
