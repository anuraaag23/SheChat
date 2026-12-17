import CoreBluetooth
import Flutter
import Foundation

final class BleMeshManager: NSObject, FlutterStreamHandler {
  static let methodChannelName = "com.shechat.app/ble_mesh"
  static let eventChannelName = "com.shechat.app/ble_mesh_events"

  // Wire-compatible dual-role BLE Mesh GATT UUIDs
  static let serviceUUID = CBUUID(string: "F47B5E2D-4A9E-4C5A-9B3F-8E1D2C3A4B5C")
  static let characteristicUUID = CBUUID(string: "A1B2C3D4-E5F6-4A5B-8C9D-0E1F2A3B4C5D")

  private static let maxFrameBytes = 65536
  private static let maxConnections = 8

  private final class CentralPeerLink {
    let peripheral: CBPeripheral
    var characteristic: CBCharacteristic?
    var writeQueue: [Data] = []
    var writeInFlight = false
    var ready = false

    init(peripheral: CBPeripheral) {
      self.peripheral = peripheral
    }
  }

  private final class PeripheralPeerLink {
    let central: CBCentral
    var notifyQueue: [Data] = []

    init(central: CBCentral) {
      self.central = central
    }
  }

  private let methodChannel: FlutterMethodChannel
  private let eventChannel: FlutterEventChannel
  private let bleQueue = DispatchQueue(label: "com.shechat.app.ble_mesh")

  private var eventSink: FlutterEventSink?
  private var centralManager: CBCentralManager?
  private var peripheralManager: CBPeripheralManager?
  private var serverCharacteristic: CBMutableCharacteristic?

  private var meshActive = false
  private var myPeerIdData = Data()

  private var centralPeers: [String: CentralPeerLink] = [:]
  private var connectingIds: Set<String> = []
  private var peripheralPeers: [String: PeripheralPeerLink] = [:]

  init(messenger: FlutterBinaryMessenger) {
    self.methodChannel = FlutterMethodChannel(
      name: BleMeshManager.methodChannelName,
      binaryMessenger: messenger
    )
    self.eventChannel = FlutterEventChannel(
      name: BleMeshManager.eventChannelName,
      binaryMessenger: messenger
    )
    super.init()
    methodChannel.setMethodCallHandler(handleMethodCall)
    eventChannel.setStreamHandler(self)
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    self.eventSink = events
    emitState(currentStateString())
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    self.eventSink = nil
    return nil
  }

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "startMesh":
      bleQueue.async { [weak self] in
        self?.startMeshOnQueue(result: result)
      }
    case "stopMesh":
      bleQueue.async { [weak self] in
        self?.stopMeshOnQueue()
        DispatchQueue.main.async { result(nil) }
      }
    case "configureBle":
      let args = call.arguments as? [String: Any]
      let peerHex = args?["peerIdHex"] as? String
      bleQueue.async { [weak self] in
        if let hex = peerHex, let parsed = self?.decodeHex8(hex), parsed.count == 8 {
          self?.myPeerIdData = parsed
        }
        DispatchQueue.main.async { result(nil) }
      }
    case "broadcastPacket":
      guard let args = call.arguments as? [String: Any],
            let typedData = args["data"] as? FlutterStandardTypedData,
            !typedData.data.isEmpty,
            typedData.data.count <= BleMeshManager.maxFrameBytes else {
        result(FlutterError(code: "INVALID_PACKET", message: "Packet bytes invalid", details: nil))
        return
      }
      let exclude = args["excludeAddress"] as? String
      bleQueue.async { [weak self] in
        self?.broadcastBytes(typedData.data, excludeAddress: exclude)
        DispatchQueue.main.async { result(nil) }
      }
    case "sendPacketToPeer":
      guard let args = call.arguments as? [String: Any],
            let address = args["address"] as? String,
            let typedData = args["data"] as? FlutterStandardTypedData,
            !address.isEmpty,
            !typedData.data.isEmpty,
            typedData.data.count <= BleMeshManager.maxFrameBytes else {
        result(false)
        return
      }
      bleQueue.async { [weak self] in
        let ok = self?.sendBytesToPeer(address: address, data: typedData.data) ?? false
        DispatchQueue.main.async { result(ok) }
      }
    case "getAdapterStatus":
      bleQueue.async { [weak self] in
        let state = self?.currentStateString() ?? "unknown"
        DispatchQueue.main.async { result(state) }
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func decodeHex8(_ hex: String) -> Data? {
    let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard clean.count >= 16 else { return nil }
    var data = Data(capacity: 8)
    var index = clean.startIndex
    for _ in 0..<8 {
      let next = clean.index(index, offsetBy: 2)
      guard let byte = UInt8(clean[index..<next], radix: 16) else { return nil }
      data.append(byte)
      index = next
    }
    return data
  }

  private func startMeshOnQueue(result: @escaping FlutterResult) {
    meshActive = true
    if centralManager == nil {
      centralManager = CBCentralManager(delegate: self, queue: bleQueue)
    }
    if peripheralManager == nil {
      peripheralManager = CBPeripheralManager(delegate: self, queue: bleQueue)
    }
    startRolesIfReady()
    let state = currentStateString()
    emitState(state)
    DispatchQueue.main.async { result(state) }
  }

  private func stopMeshOnQueue() {
    meshActive = false
    centralManager?.stopScan()
    for link in centralPeers.values {
      centralManager?.cancelPeripheralConnection(link.peripheral)
    }
    centralPeers.removeAll()
    connectingIds.removeAll()
    peripheralManager?.stopAdvertising()
    peripheralManager?.removeAllServices()
    serverCharacteristic = nil
    peripheralPeers.removeAll()
  }

  private func startRolesIfReady() {
    guard meshActive else { return }
    if centralManager?.state == .poweredOn {
      centralManager?.scanForPeripherals(
        withServices: [BleMeshManager.serviceUUID],
        options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
      )
    }
    if peripheralManager?.state == .poweredOn {
      setupPeripheralServiceIfNeeded()
      if peripheralManager?.isAdvertising == false {
        var advData: [String: Any] = [
          CBAdvertisementDataServiceUUIDsKey: [BleMeshManager.serviceUUID]
        ]
        if !myPeerIdData.isEmpty {
          advData[CBAdvertisementDataLocalNameKey] = nil
        }
        peripheralManager?.startAdvertising(advData)
      }
    }
  }

  private func setupPeripheralServiceIfNeeded() {
    guard serverCharacteristic == nil, let pm = peripheralManager else { return }
    let meshChar = CBMutableCharacteristic(
      type: BleMeshManager.characteristicUUID,
      properties: [.read, .write, .writeWithoutResponse, .notify],
      value: nil,
      permissions: [.readable, .writeable]
    )
    let service = CBMutableService(type: BleMeshManager.serviceUUID, primary: true)
    service.characteristics = [meshChar]
    pm.add(service)
    serverCharacteristic = meshChar
  }

  private func currentStateString() -> String {
    guard let central = centralManager else {
      return "unknown"
    }
    switch central.state {
    case .poweredOn:
      return "poweredOn"
    case .poweredOff, .resetting:
      return "poweredOff"
    case .unauthorized:
      return "unauthorized"
    case .unsupported:
      return "unsupported"
    case .unknown:
      return "unknown"
    @unknown default:
      return "unknown"
    }
  }

  private func activeConnectionCount() -> Int {
    return Set(centralPeers.keys).union(peripheralPeers.keys).count
  }

  private func broadcastBytes(_ data: Data, excludeAddress: String?) {
    let addresses = Set(centralPeers.keys).union(peripheralPeers.keys)
    for addr in addresses where addr != excludeAddress {
      _ = sendBytesToPeer(address: addr, data: data)
    }
  }

  @discardableResult
  private func sendBytesToPeer(address: String, data: Data) -> Bool {
    if let centralLink = centralPeers[address],
       centralLink.ready,
       centralLink.characteristic != nil {
      if centralLink.writeQueue.count >= 4096 {
        centralLink.writeQueue.removeFirst()
      }
      centralLink.writeQueue.append(data)
      drainCentralWriteQueue(centralLink)
      return true
    }

    if let peripheralLink = peripheralPeers[address], serverCharacteristic != nil {
      if peripheralLink.notifyQueue.count >= 4096 {
        peripheralLink.notifyQueue.removeFirst()
      }
      peripheralLink.notifyQueue.append(data)
      drainPeripheralNotifyQueue(peripheralLink)
      return true
    }

    return false
  }

  private func drainCentralWriteQueue(_ link: CentralPeerLink) {
    guard !link.writeInFlight, !link.writeQueue.isEmpty, let meshChar = link.characteristic else {
      return
    }
    let next = link.writeQueue.removeFirst()
    link.writeInFlight = true
    link.peripheral.writeValue(next, for: meshChar, type: .withResponse)
  }

  private func drainPeripheralNotifyQueue(_ link: PeripheralPeerLink) {
    guard let pm = peripheralManager, let meshChar = serverCharacteristic else { return }
    while !link.notifyQueue.isEmpty {
      let next = link.notifyQueue.first!
      let sent = pm.updateValue(next, for: meshChar, onSubscribedCentrals: [link.central])
      if sent {
        link.notifyQueue.removeFirst()
      } else {
        break
      }
    }
  }

  private func emitState(_ state: String) {
    DispatchQueue.main.async { [weak self] in
      self?.eventSink?(["event": "stateChanged", "state": state])
    }
  }

  private func emitPeerConnected(address: String, rssi: Int?) {
    DispatchQueue.main.async { [weak self] in
      var payload: [String: Any] = ["event": "peerConnected", "peerAddress": address]
      if let rssi = rssi { payload["rssi"] = rssi }
      self?.eventSink?(payload)
    }
  }

  private func emitPeerDisconnected(address: String) {
    DispatchQueue.main.async { [weak self] in
      self?.eventSink?(["event": "peerDisconnected", "peerAddress": address])
    }
  }

  private func emitPacketReceived(address: String, data: Data) {
    DispatchQueue.main.async { [weak self] in
      self?.eventSink?([
        "event": "packetReceived",
        "peerAddress": address,
        "data": FlutterStandardTypedData(bytes: data),
      ])
    }
  }
}

extension BleMeshManager: CBCentralManagerDelegate {
  func centralManagerDidUpdateState(_ central: CBCentralManager) {
    emitState(currentStateString())
    if central.state == .poweredOn {
      startRolesIfReady()
    } else {
      centralPeers.removeAll()
      connectingIds.removeAll()
    }
  }

  func centralManager(
    _ central: CBCentralManager,
    didDiscover peripheral: CBPeripheral,
    advertisementData: [String: Any],
    rssi RSSI: NSNumber
  ) {
    guard meshActive, activeConnectionCount() < BleMeshManager.maxConnections else { return }
    let addr = peripheral.identifier.uuidString
    if centralPeers[addr] != nil || connectingIds.contains(addr) { return }
    connectingIds.insert(addr)
    let link = CentralPeerLink(peripheral: peripheral)
    centralPeers[addr] = link
    peripheral.delegate = self
    central.connect(peripheral, options: nil)
  }

  func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    let addr = peripheral.identifier.uuidString
    connectingIds.remove(addr)
    peripheral.discoverServices([BleMeshManager.serviceUUID])
  }

  func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
    let addr = peripheral.identifier.uuidString
    connectingIds.remove(addr)
    centralPeers.removeValue(forKey: addr)
  }

  func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
    let addr = peripheral.identifier.uuidString
    connectingIds.remove(addr)
    centralPeers.removeValue(forKey: addr)
    if peripheralPeers[addr] == nil {
      emitPeerDisconnected(address: addr)
    }
  }
}

extension BleMeshManager: CBPeripheralDelegate {
  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    guard error == nil else { return }
    for service in peripheral.services ?? [] where service.uuid == BleMeshManager.serviceUUID {
      peripheral.discoverCharacteristics([BleMeshManager.characteristicUUID], for: service)
    }
  }

  func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
    guard error == nil else { return }
    let addr = peripheral.identifier.uuidString
    guard let link = centralPeers[addr] else { return }
    for char in service.characteristics ?? [] where char.uuid == BleMeshManager.characteristicUUID {
      link.characteristic = char
      peripheral.setNotifyValue(true, for: char)
    }
    if link.characteristic != nil && !link.ready {
      link.ready = true
      emitPeerConnected(address: addr, rssi: nil)
    }
  }

  func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
    guard error == nil, characteristic.uuid == BleMeshManager.characteristicUUID,
          let value = characteristic.value,
          !value.isEmpty,
          value.count <= BleMeshManager.maxFrameBytes else {
      return
    }
    emitPacketReceived(address: peripheral.identifier.uuidString, data: value)
  }

  func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
    let addr = peripheral.identifier.uuidString
    guard let link = centralPeers[addr] else { return }
    link.writeInFlight = false
    if error != nil {
      link.writeQueue.removeAll()
      return
    }
    drainCentralWriteQueue(link)
  }
}

extension BleMeshManager: CBPeripheralManagerDelegate {
  func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
    if peripheral.state == .poweredOn {
      startRolesIfReady()
    } else {
      serverCharacteristic = nil
      peripheralPeers.removeAll()
    }
  }

  func peripheralManager(
    _ peripheral: CBPeripheralManager,
    central: CBCentral,
    didSubscribeTo characteristic: CBCharacteristic
  ) {
    guard characteristic.uuid == BleMeshManager.characteristicUUID else { return }
    let addr = central.identifier.uuidString
    peripheralPeers[addr] = PeripheralPeerLink(central: central)
    emitPeerConnected(address: addr, rssi: nil)
  }

  func peripheralManager(
    _ peripheral: CBPeripheralManager,
    central: CBCentral,
    didUnsubscribeFrom characteristic: CBCharacteristic
  ) {
    let addr = central.identifier.uuidString
    peripheralPeers.removeValue(forKey: addr)
    if centralPeers[addr] == nil {
      emitPeerDisconnected(address: addr)
    }
  }

  func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
    if request.characteristic.uuid == BleMeshManager.characteristicUUID {
      request.value = Data()
      peripheral.respond(to: request, withResult: .success)
    } else {
      peripheral.respond(to: request, withResult: .requestNotSupported)
    }
  }

  func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
    for req in requests {
      if req.characteristic.uuid == BleMeshManager.characteristicUUID, let val = req.value {
        if !val.isEmpty && val.count <= BleMeshManager.maxFrameBytes {
          emitPacketReceived(address: req.central.identifier.uuidString, data: val)
        }
        peripheral.respond(to: req, withResult: .success)
      } else {
        peripheral.respond(to: req, withResult: .requestNotSupported)
      }
    }
  }

  func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
    for link in peripheralPeers.values {
      drainPeripheralNotifyQueue(link)
    }
  }
}
