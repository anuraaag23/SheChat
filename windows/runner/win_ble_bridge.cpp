#include "win_ble_bridge.h"

#include <winrt/Windows.Devices.Bluetooth.Advertisement.h>
#include <winrt/Windows.Devices.Bluetooth.GenericAttributeProfile.h>
#include <winrt/Windows.Devices.Bluetooth.h>
#include <winrt/Windows.Devices.Radios.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Security.Cryptography.h>
#include <winrt/Windows.Storage.Streams.h>

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <iomanip>
#include <map>
#include <mutex>
#include <sstream>
#include <thread>

namespace shechat {

namespace wdb = winrt::Windows::Devices::Bluetooth;
namespace wda = winrt::Windows::Devices::Bluetooth::Advertisement;
namespace wdg = winrt::Windows::Devices::Bluetooth::GenericAttributeProfile;
namespace wdr = winrt::Windows::Devices::Radios;
namespace wsc = winrt::Windows::Security::Cryptography;
namespace wss = winrt::Windows::Storage::Streams;

namespace {

// Wire-compatible dual-role BLE Mesh GATT UUIDs.
const winrt::guid kServiceUuid{
    0xF47B5E2D, 0x4A9E, 0x4C5A, {0x9B, 0x3F, 0x8E, 0x1D, 0x2C, 0x3A, 0x4B, 0x5C}};
const winrt::guid kCharUuid{
    0xA1B2C3D4, 0xE5F6, 0x4A5B, {0x8C, 0x9D, 0x0E, 0x1F, 0x2A, 0x3B, 0x4C, 0x5D}};

std::string FormatBtAddress(uint64_t addr) {
  std::ostringstream oss;
  oss << std::uppercase << std::hex << std::setfill('0');
  for (int i = 5; i >= 0; --i) {
    if (i < 5) oss << ':';
    oss << std::setw(2) << ((addr >> (i * 8)) & 0xFF);
  }
  return oss.str();
}

wss::IBuffer ToBuffer(const std::vector<uint8_t>& bytes) {
  wss::DataWriter writer;
  if (!bytes.empty()) {
    writer.WriteBytes(bytes);
  }
  return writer.DetachBuffer();
}

std::vector<uint8_t> FromBuffer(const wss::IBuffer& buf) {
  if (!buf || buf.Length() == 0) return {};
  wss::DataReader reader = wss::DataReader::FromBuffer(buf);
  std::vector<uint8_t> out(buf.Length());
  reader.ReadBytes(out);
  return out;
}

}  // namespace

class WinBleBridge::Impl {
 public:
  explicit Impl(BleCallbacks cb) : cb_(std::move(cb)) {}

  ~Impl() { StopMesh(); }

  std::string StartMesh() {
    std::lock_guard<std::mutex> lock(api_mutex_);
    if (running_.load()) return current_state_;
    running_.store(true);

    std::string initial_state = "poweredOff";
    std::mutex init_mu;
    std::condition_variable init_cv;
    bool init_done = false;

    worker_ = std::thread([&]() {
      winrt::init_apartment(winrt::apartment_type::multi_threaded);
      std::string state = "unsupported";
      try {
        auto adapter = wdb::BluetoothAdapter::GetDefaultAsync().get();
        if (!adapter || !adapter.IsLowEnergySupported()) {
          state = "unsupported";
        } else {
          auto radio = adapter.GetRadioAsync().get();
          if (radio && radio.State() == wdr::RadioState::On) {
            state = "poweredOn";
          } else {
            state = "poweredOff";
          }
          if (radio) {
            radio_ = radio;
            radio_token_ = radio_.StateChanged([this](wdr::Radio const& r, auto const&) {
              std::string next = r.State() == wdr::RadioState::On ? "poweredOn" : "poweredOff";
              current_state_ = next;
              if (cb_.on_adapter_state) cb_.on_adapter_state(next);
            });
          }
          StartScannerAndServer(adapter);
        }
      } catch (...) {
        state = "unsupported";
      }

      current_state_ = state;
      {
        std::lock_guard<std::mutex> lk(init_mu);
        initial_state = state;
        init_done = true;
      }
      init_cv.notify_one();

      while (running_.load()) {
        std::this_thread::sleep_for(std::chrono::milliseconds(200));
      }

      CleanupWinRt();
      winrt::uninit_apartment();
    });

    std::unique_lock<std::mutex> lk(init_mu);
    init_cv.wait_for(lk, std::chrono::seconds(4), [&]() { return init_done; });
    if (cb_.on_adapter_state) cb_.on_adapter_state(initial_state);
    return initial_state;
  }

  void StopMesh() {
    running_.store(false);
    if (worker_.joinable()) {
      worker_.join();
    }
  }

  void Configure(const std::string& peer_id_hex, const std::string& power_mode) {
    std::lock_guard<std::mutex> lk(data_mutex_);
    peer_id_hex_ = peer_id_hex;
    power_mode_ = power_mode;
  }

  void BroadcastPacket(const std::vector<uint8_t>& data, const std::string& exclude_addr) {
    std::vector<std::string> addrs;
    {
      std::lock_guard<std::mutex> lk(data_mutex_);
      for (auto const& kv : central_chars_) {
        if (kv.first != exclude_addr) addrs.push_back(kv.first);
      }
    }
    for (auto const& addr : addrs) {
      SendPacketToPeer(addr, data);
    }

    wdg::GattLocalCharacteristic server_char{nullptr};
    {
      std::lock_guard<std::mutex> lk(data_mutex_);
      server_char = server_char_;
    }
    if (server_char && !data.empty()) {
      try {
        server_char.NotifyValueAsync(ToBuffer(data));
      } catch (...) {}
    }
  }

  bool SendPacketToPeer(const std::string& address, const std::vector<uint8_t>& data) {
    if (data.empty()) return false;
    wdg::GattCharacteristic ch{nullptr};
    {
      std::lock_guard<std::mutex> lk(data_mutex_);
      auto it = central_chars_.find(address);
      if (it != central_chars_.end()) ch = it->second;
    }
    if (ch) {
      try {
        auto status = ch.WriteValueAsync(
            ToBuffer(data), wdg::GattWriteOption::WriteWithoutResponse).get();
        return status == wdg::GattCommunicationStatus::Success;
      } catch (...) {}
    }

    wdg::GattLocalCharacteristic server_char{nullptr};
    {
      std::lock_guard<std::mutex> lk(data_mutex_);
      server_char = server_char_;
    }
    if (server_char) {
      try {
        server_char.NotifyValueAsync(ToBuffer(data));
        return true;
      } catch (...) {}
    }
    return false;
  }

 private:
  struct CentralConn {
    wdb::BluetoothLEDevice device{nullptr};
    wdg::GattCharacteristic ch{nullptr};
    winrt::event_token notify_token{};
    winrt::event_token status_token{};
  };

  void StartScannerAndServer(const wdb::BluetoothAdapter& adapter) {
    // 1) Central GATT Scanner for SheChat mesh peers advertising SERVICE_UUID
    try {
      watcher_ = wda::BluetoothLEAdvertisementWatcher();
      watcher_.ScanningMode(wda::BluetoothLEScanningMode::Active);
      wda::BluetoothLEAdvertisementFilter filter;
      filter.Advertisement().ServiceUuids().Append(kServiceUuid);
      watcher_.AdvertisementFilter(filter);
      watcher_token_ = watcher_.Received(
          [this](wda::BluetoothLEAdvertisementWatcher const&,
                 wda::BluetoothLEAdvertisementReceivedEventArgs const& args) {
            OnAdvertisement(args.BluetoothAddress(), args.RawSignalStrengthInDBm());
          });
      watcher_.Start();
    } catch (...) {}

    // 2) Peripheral GATT Server when Windows hardware supports peripheral role
    try {
      if (adapter.IsPeripheralRoleSupported()) {
        auto svc_res = wdg::GattServiceProvider::CreateAsync(kServiceUuid).get();
        if (svc_res.Error() == wdb::BluetoothError::Success) {
          service_provider_ = svc_res.ServiceProvider();
          wdg::GattLocalCharacteristicParameters params;
          params.CharacteristicProperties(
              wdg::GattCharacteristicProperties::Read |
              wdg::GattCharacteristicProperties::Write |
              wdg::GattCharacteristicProperties::WriteWithoutResponse |
              wdg::GattCharacteristicProperties::Notify);
          params.ReadProtectionLevel(wdg::GattProtectionLevel::Plain);
          params.WriteProtectionLevel(wdg::GattProtectionLevel::Plain);
          auto ch_res = service_provider_.Service().CreateCharacteristicAsync(
              kCharUuid, params).get();
          if (ch_res.Error() == wdb::BluetoothError::Success) {
            auto server_ch = ch_res.Characteristic();
            write_token_ = server_ch.WriteRequested(
                [this](wdg::GattLocalCharacteristic const&,
                       wdg::GattWriteRequestedEventArgs const& args) {
                  try {
                    auto deferral = args.GetDeferral();
                    auto req = args.GetRequestAsync().get();
                    auto bytes = FromBuffer(req.Value());
                    std::string addr = "win-central";
                    if (args.Session() && args.Session().DeviceId()) {
                      addr = winrt::to_string(args.Session().DeviceId().Id());
                    }
                    if (!bytes.empty() && cb_.on_packet) {
                      cb_.on_packet(addr, std::move(bytes));
                    }
                    if (req.Option() == wdg::GattWriteOption::WriteWithResponse) {
                      req.Respond();
                    }
                    deferral.Complete();
                  } catch (...) {}
                });
            read_token_ = server_ch.ReadRequested(
                [](wdg::GattLocalCharacteristic const&,
                   wdg::GattReadRequestedEventArgs const& args) {
                  try {
                    auto deferral = args.GetDeferral();
                    auto req = args.GetRequestAsync().get();
                    req.RespondWithValue(wss::DataWriter().DetachBuffer());
                    deferral.Complete();
                  } catch (...) {}
                });
            {
              std::lock_guard<std::mutex> lk(data_mutex_);
              server_char_ = server_ch;
            }
            wdg::GattServiceProviderAdvertisingParameters adv_params;
            adv_params.IsConnectable(true);
            adv_params.IsDiscoverable(true);
            service_provider_.StartAdvertising(adv_params);
          }
        }
      }
    } catch (...) {}
  }

  void OnAdvertisement(uint64_t bt_addr, int16_t rssi) {
    if (!running_.load()) return;
    std::string addr = FormatBtAddress(bt_addr);
    {
      std::lock_guard<std::mutex> lk(data_mutex_);
      if (central_conns_.count(addr) || connecting_.count(addr) || central_conns_.size() >= 8) {
        return;
      }
      connecting_[addr] = true;
    }

    std::thread([this, bt_addr, addr, rssi]() {
      winrt::init_apartment(winrt::apartment_type::multi_threaded);
      try {
        auto dev = wdb::BluetoothLEDevice::FromBluetoothAddressAsync(bt_addr).get();
        if (dev) {
          auto svcs = dev.GetGattServicesForUuidAsync(
              kServiceUuid, wdb::BluetoothCacheMode::Uncached).get();
          if (svcs.Status() == wdg::GattCommunicationStatus::Success &&
              svcs.Services().Size() > 0) {
            auto svc = svcs.Services().GetAt(0);
            auto chars = svc.GetCharacteristicsForUuidAsync(
                kCharUuid, wdb::BluetoothCacheMode::Uncached).get();
            if (chars.Status() == wdg::GattCommunicationStatus::Success &&
                chars.Characteristics().Size() > 0) {
              auto ch = chars.Characteristics().GetAt(0);
              ch.WriteClientCharacteristicConfigurationDescriptorAsync(
                  wdg::GattClientCharacteristicConfigurationDescriptorValue::Notify).get();

              CentralConn conn;
              conn.device = dev;
              conn.ch = ch;
              conn.notify_token = ch.ValueChanged(
                  [this, addr](wdg::GattCharacteristic const&,
                               wdg::GattValueChangedEventArgs const& ev) {
                    auto bytes = FromBuffer(ev.CharacteristicValue());
                    if (!bytes.empty() && cb_.on_packet) {
                      cb_.on_packet(addr, std::move(bytes));
                    }
                  });
              conn.status_token = dev.ConnectionStatusChanged(
                  [this, addr](wdb::BluetoothLEDevice const& d, auto const&) {
                    if (d.ConnectionStatus() == wdb::BluetoothConnectionStatus::Disconnected) {
                      DropCentralPeer(addr);
                    }
                  });
              {
                std::lock_guard<std::mutex> lk(data_mutex_);
                central_conns_.insert_or_assign(addr, std::move(conn));
                central_chars_.insert_or_assign(addr, ch);
                connecting_.erase(addr);
              }
              if (cb_.on_peer_connected) cb_.on_peer_connected(addr, rssi);
              winrt::uninit_apartment();
              return;
            }
          }
        }
      } catch (...) {}
      {
        std::lock_guard<std::mutex> lk(data_mutex_);
        connecting_.erase(addr);
      }
      winrt::uninit_apartment();
    }).detach();
  }

  void DropCentralPeer(const std::string& addr) {
    bool removed = false;
    {
      std::lock_guard<std::mutex> lk(data_mutex_);
      auto it = central_conns_.find(addr);
      if (it != central_conns_.end()) {
        try {
          if (it->second.ch) it->second.ch.ValueChanged(it->second.notify_token);
          if (it->second.device) {
            it->second.device.ConnectionStatusChanged(it->second.status_token);
            it->second.device.Close();
          }
        } catch (...) {}
        central_conns_.erase(it);
        central_chars_.erase(addr);
        removed = true;
      }
    }
    if (removed && cb_.on_peer_disconnected) {
      cb_.on_peer_disconnected(addr);
    }
  }

  void CleanupWinRt() {
    try {
      if (watcher_) {
        watcher_.Received(watcher_token_);
        watcher_.Stop();
        watcher_ = nullptr;
      }
    } catch (...) {}
    try {
      if (service_provider_) {
        service_provider_.StopAdvertising();
        service_provider_ = nullptr;
      }
    } catch (...) {}
    try {
      if (radio_) {
        radio_.StateChanged(radio_token_);
        radio_ = nullptr;
      }
    } catch (...) {}

    std::lock_guard<std::mutex> lk(data_mutex_);
    for (auto& kv : central_conns_) {
      try {
        if (kv.second.ch) kv.second.ch.ValueChanged(kv.second.notify_token);
        if (kv.second.device) {
          kv.second.device.ConnectionStatusChanged(kv.second.status_token);
          kv.second.device.Close();
        }
      } catch (...) {}
    }
    central_conns_.clear();
    central_chars_.clear();
    connecting_.clear();
    server_char_ = nullptr;
  }

  BleCallbacks cb_;
  std::atomic<bool> running_{false};
  std::string current_state_ = "poweredOff";
  std::mutex api_mutex_;
  std::mutex data_mutex_;
  std::thread worker_;

  wdr::Radio radio_{nullptr};
  winrt::event_token radio_token_{};
  wda::BluetoothLEAdvertisementWatcher watcher_{nullptr};
  winrt::event_token watcher_token_{};
  wdg::GattServiceProvider service_provider_{nullptr};
  wdg::GattLocalCharacteristic server_char_{nullptr};
  winrt::event_token write_token_{};
  winrt::event_token read_token_{};

  std::map<std::string, CentralConn> central_conns_;
  std::map<std::string, wdg::GattCharacteristic> central_chars_;
  std::map<std::string, bool> connecting_;
  std::string peer_id_hex_;
  std::string power_mode_ = "auto";
};

WinBleBridge::WinBleBridge(BleCallbacks callbacks)
    : impl_(std::make_unique<Impl>(std::move(callbacks))) {}

WinBleBridge::~WinBleBridge() = default;

std::string WinBleBridge::StartMesh() { return impl_->StartMesh(); }
void WinBleBridge::StopMesh() { impl_->StopMesh(); }
void WinBleBridge::Configure(const std::string& peer_id_hex, const std::string& power_mode) {
  impl_->Configure(peer_id_hex, power_mode);
}
void WinBleBridge::BroadcastPacket(const std::vector<uint8_t>& data, const std::string& exclude_address) {
  impl_->BroadcastPacket(data, exclude_address);
}
bool WinBleBridge::SendPacketToPeer(const std::string& address, const std::vector<uint8_t>& data) {
  return impl_->SendPacketToPeer(address, data);
}

}  // namespace shechat
