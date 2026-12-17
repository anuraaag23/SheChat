import CoreBluetooth
import FlutterMacOS
import Foundation

final class BleMeshManager: NSObject, FlutterStreamHandler {
  static let methodChannelName = "com.shechat.app/ble_mesh"
  static let eventChannelName = "com.shechat.app/ble_mesh_events"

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
  private let bleQueue = DispatchQueue(label: "com.shechat.app.mac.ble_mesh")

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
            let typedData = args["data"] as? FlutterStandardTypedData else {
        result(FlutterError(code: "BAD_ARGS", message: "Missing data", details: nil))
        return
      }
      let exclude = args["excludeAddress"] as? String
      let payload = typedData.data
      bleQueue.async { [weak self] in
        self?.broadcastOnQueue(payload, excludeAddress: exclude)
        DispatchQueue.main.async { result(nil) }
      }
    case "sendPacketToPeer":
      guard let args = call.arguments as? [String: Any],
            let address = args["address"] as? String,
            let typedData = args["data"] as? FlutterStandardTypedData else {
        result(false)
        return
      }
      let payload = typedData.data
      bleQueue.async { [weak self] in
        let ok = self?.sendToPeerOnQueue(address: address, data: payload) ?? false
        DispatchQueue.main.async { result(ok) }
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func startMeshOnQueue(result: @escaping FlutterResult) {
    meshActive = true
    if centralManager == nil {
      centralManager = CBCentralManager(delegate: self, queue: bleQueue)
    }
    if peripheralManager == nil {
      peripheralManager = CBPeripheralManager(delegate: self, queue: bleQueue)
    }
    if centralManager?.state == .poweredOn {
      startScanningAndDiscovery()
    }
    if peripheralManager?.state == .poweredOn {
      setupPeripheralServiceAndAdvertise()
    }
    let stateStr = currentStateString()
    emitState(stateStr)
    DispatchQueue.main.async { result(stateStr) }
  }

  private func stopMeshOnQueue() {
    meshActive = false
    centralManager?.stopScan()
    peripheralManager?.stopAdvertising()
    peripheralManager?.removeAllServices()
    for link in centralPeers.values {
      centralManager?.cancelPeripheralConnection(link.peripheral)
    }
    centralPeers.removeAll()
    connectingIds.removeAll()
    peripheralPeers.removeAll()
    serverCharacteristic = nil
  }

  private func startScanningAndDiscovery() {
    guard meshActive, let cm = centralManager, cm.state == .poweredOn else { return }
    cm.scanForPeripherals(
      withServices: [BleMeshManager.serviceUUID],
      options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
    )
    for peripheral in cm.retrieveConnectedPeripherals(withServices: [BleMeshManager.serviceUUID]) {
      let id = peripheral.identifier.uuidString
      if centralPeers[id] == nil && !connectingIds.contains(id) && centralPeers.count < BleMeshManager.maxConnections {
        connectingIds.insert(id)
        let link = CentralPeerLink(peripheral: peripheral)
        centralPeers[id] = link
        peripheral.delegate = self
        cm.connect(peripheral, options: nil)
      }
    }
  }

  private func setupPeripheralServiceAndAdvertise() {
    guard meshActive, let pm = peripheralManager, pm.state == .poweredOn else { return }
    pm.removeAllServices()
    let ch = CBMutableCharacteristic(
      type: BleMeshManager.characteristicUUID,
      properties: [.read, .write, .writeWithoutResponse, .notify],
      value: nil,
      permissions: [.readable, .writeable]
    )
    let svc = CBMutableService(type: BleMeshManager.serviceUUID, primary: true)
    svc.characteristics = [ch]
    self.serverCharacteristic = ch
    pm.add(svc)
    pm.startAdvertising([
      CBAdvertisementDataServiceUUIDsKey: [BleMeshManager.serviceUUID],
      CBAdvertisementDataLocalNameKey: "SheChat",
    ])
  }

  private func broadcastOnQueue(_ data: Data, excludeAddress: String?) {
    guard meshActive, !data.isEmpty, data.count <= BleMeshManager.maxFrameBytes else { return }
    for (addr, link) in centralPeers where addr != excludeAddress {
      enqueueCentralWrite(link, data: data)
    }
    for (addr, link) in peripheralPeers where addr != excludeAddress {
      link.notifyQueue.append(data)
    }
    flushPeripheralNotifications()
  }

  private func sendToPeerOnQueue(address: String, data: Data) -> Bool {
    guard meshActive, !data.isEmpty, data.count <= BleMeshManager.maxFrameBytes else { return false }
    if let link = centralPeers[address], link.ready {
      enqueueCentralWrite(link, data: data)
      return true
    }
    if let pLink = peripheralPeers[address] {
      pLink.notifyQueue.append(data)
      flushPeripheralNotifications()
      return true
    }
    return false
  }

  private func enqueueCentralWrite(_ link: CentralPeerLink, data: Data) {
    guard let ch = link.characteristic else { return }
    let mtu = max(20, link.peripheral.maximumWriteValueLength(for: .withoutResponse))
    if data.count <= mtu {
      link.writeQueue.append(data)
    } else {
      var offset = 0
      while offset < data.count {
        let end = min(offset + mtu, data.count)
        link.writeQueue.append(data.subdata(in: offset..<end))
        offset = end
      }
    }
    drainCentralWrites(link, characteristic: ch)
  }

  private func drainCentralWrites(_ link: CentralPeerLink, characteristic: CBCharacteristic) {
    guard !link.writeInFlight, !link.writeQueue.isEmpty else { return }
    link.writeInFlight = true
    let next = link.writeQueue.removeFirst()
    let writeType: CBCharacteristicWriteType = characteristic.properties.contains(.writeWithoutResponse)
      ? .withoutResponse
      : .withResponse
    link.peripheral.writeValue(next, for: characteristic, type: writeType)
    if writeType == .withoutResponse {
      bleQueue.asyncAfter(deadline: .now() + 0.008) { [weak self, weak link] in
        guard let self, let link else { return }
        link.writeInFlight = false
        if let ch = link.characteristic {
          self.drainCentralWrites(link, characteristic: ch)
        }
      }
    }
  }

  private func flushPeripheralNotifications() {
    guard let pm = peripheralManager, let ch = serverCharacteristic, pm.state == .poweredOn else { return }
    for link in peripheralPeers.values {
      while let next = link.notifyQueue.first {
        let sent = pm.updateValue(next, for: ch, onSubscribedCentrals: [link.central])
        if sent {
          link.notifyQueue.removeFirst()
        } else {
          break
        }
      }
    }
  }

  private func currentStateString() -> String {
    guard let cm = centralManager else { return "unknown" }
    switch cm.state {
    case .poweredOn: return "poweredOn"
    case .poweredOff: return "poweredOff"
    case .unauthorized: return "unauthorized"
    case .unsupported: return "unsupported"
    default: return "unknown"
    }
  }

  private func emitState(_ state: String) {
    emitEvent(["type": "adapterState", "state": state])
  }

  private func emitEvent(_ payload: [String: Any]) {
    DispatchQueue.main.async { [weak self] in
      self?.eventSink?(payload)
    }
  }

  private func decodeHex8(_ hex: String) -> Data? {
    let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
    guard clean.count >= 16 else { return nil }
    var out = Data(capacity: 8)
    var idx = clean.startIndex
    for _ in 0..<8 {
      let nextIdx = clean.index(idx, offsetBy: 2)
      guard let byte = UInt8(clean[idx..<nextIdx], radix: 16) else { return nil }
      out.append(byte)
      idx = nextIdx
    }
    return out
  }
}

extension BleMeshManager: CBCentralManagerDelegate {
  func centralManagerDidUpdateState(_ central: CBCentralManager) {
    emitState(currentStateString())
    if central.state == .poweredOn && meshActive {
      startScanningAndDiscovery()
    }
  }

  func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
    guard meshActive else { return }
    let id = peripheral.identifier.uuidString
    guard centralPeers[id] == nil, !connectingIds.contains(id), centralPeers.count < BleMeshManager.maxConnections else {
      return
    }
    connectingIds.insert(id)
    let link = CentralPeerLink(peripheral: peripheral)
    centralPeers[id] = link
    peripheral.delegate = self
    central.connect(peripheral, options: nil)
  }

  func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    let id = peripheral.identifier.uuidString
    connectingIds.remove(id)
    peripheral.discoverServices([BleMeshManager.serviceUUID])
  }

  func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
    let id = peripheral.identifier.uuidString
    connectingIds.remove(id)
    centralPeers.removeValue(forKey: id)
  }

  func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
    let id = peripheral.identifier.uuidString
    connectingIds.remove(id)
    centralPeers.removeValue(forKey: id)
    emitEvent(["type": "peerDisconnected", "address": id])
  }
}

extension BleMeshManager: CBPeripheralDelegate {
  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    guard error == nil, let services = peripheral.services else { return }
    for svc in services where svc.uuid == BleMeshManager.serviceUUID {
      peripheral.discoverCharacteristics([BleMeshManager.characteristicUUID], for: svc)
    }
  }

  func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
    guard error == nil, let chars = service.characteristics else { return }
    let id = peripheral.identifier.uuidString
    for ch in chars where ch.uuid == BleMeshManager.characteristicUUID {
      centralPeers[id]?.characteristic = ch
      centralPeers[id]?.ready = true
      peripheral.setNotifyValue(true, for: ch)
      emitEvent(["type": "peerConnected", "address": id, "rssi": -60])
    }
  }

  func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
    guard error == nil, let data = characteristic.value, !data.isEmpty else { return }
    let id = peripheral.identifier.uuidString
    emitEvent(["type": "packet", "address": id, "data": FlutterStandardTypedData(bytes: data)])
  }

  func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
    let id = peripheral.identifier.uuidString
    guard let link = centralPeers[id] else { return }
    link.writeInFlight = false
    if let ch = link.characteristic {
      drainCentralWrites(link, characteristic: ch)
    }
  }
}

extension BleMeshManager: CBPeripheralManagerDelegate {
  func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
    if peripheral.state == .poweredOn && meshActive {
      setupPeripheralServiceAndAdvertise()
    }
  }

  func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
    let id = "central-\(central.identifier.uuidString)"
    peripheralPeers[id] = PeripheralPeerLink(central: central)
    emitEvent(["type": "peerConnected", "address": id, "rssi": -60])
  }

  func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
    let id = "central-\(central.identifier.uuidString)"
    peripheralPeers.removeValue(forKey: id)
    emitEvent(["type": "peerDisconnected", "address": id])
  }

  func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
    for req in requests {
      let id = "central-\(req.central.identifier.uuidString)"
      if let data = req.value, !data.isEmpty {
        emitEvent(["type": "packet", "address": id, "data": FlutterStandardTypedData(bytes: data)])
      }
      peripheral.respond(to: req, withResult: .success)
    }
  }

  func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
    flushPeripheralNotifications()
  }
}
