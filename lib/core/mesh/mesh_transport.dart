import 'dart:async';
import 'dart:typed_data';

enum BleAdapterState {
  unknown,
  poweredOn,
  poweredOff,
  unauthorized,
  unsupported,
}

/// Event emitted by a [MeshTransport] implementation (real native BLE or test bus).
sealed class MeshTransportEvent {
  const MeshTransportEvent();
}

class MeshAdapterStateEvent extends MeshTransportEvent {
  const MeshAdapterStateEvent(this.state);
  final BleAdapterState state;
}

class MeshPeerConnectedEvent extends MeshTransportEvent {
  const MeshPeerConnectedEvent({
    required this.peerAddress,
    this.rssi,
  });
  final String peerAddress;
  final int? rssi;
}

class MeshPeerDisconnectedEvent extends MeshTransportEvent {
  const MeshPeerDisconnectedEvent(this.peerAddress);
  final String peerAddress;
}

class MeshPacketReceivedEvent extends MeshTransportEvent {
  const MeshPacketReceivedEvent({
    required this.fromAddress,
    required this.data,
  });
  final String fromAddress;
  final Uint8List data;
}

/// Abstract link-layer transport for BLE mesh communication.
abstract interface class MeshTransport {
  Stream<MeshTransportEvent> get events;
  BleAdapterState get currentAdapterState;
  Set<String> get connectedAddresses;

  Future<void> start();
  Future<void> stop();
  Future<void> broadcast(Uint8List packetBytes, {String? excludeAddress});
  Future<bool> sendToAddress(String peerAddress, Uint8List packetBytes);
  Future<void> configureBle({String? peerIdHex, String? powerMode});
  Future<void> dispose();
}

/// Deterministic in-memory mesh bus for multi-hop, courier, and security tests.
class InMemoryMeshBus {
  final Map<String, _InMemoryMeshNode> _nodes = <String, _InMemoryMeshNode>{};
  final Map<String, Set<String>> _links = <String, Set<String>>{};

  MeshTransport createNode(String nodeAddress) {
    final node = _InMemoryMeshNode(this, nodeAddress);
    _nodes[nodeAddress] = node;
    _links.putIfAbsent(nodeAddress, () => <String>{});
    return node;
  }

  void connect(String a, String b, {int rssi = -58}) {
    _links.putIfAbsent(a, () => <String>{}).add(b);
    _links.putIfAbsent(b, () => <String>{}).add(a);
    final nodeA = _nodes[a];
    final nodeB = _nodes[b];
    if (nodeA != null && nodeB != null && nodeA._started && nodeB._started) {
      nodeA._emit(MeshPeerConnectedEvent(peerAddress: b, rssi: rssi));
      nodeB._emit(MeshPeerConnectedEvent(peerAddress: a, rssi: rssi));
    }
  }

  void disconnect(String a, String b) {
    _links[a]?.remove(b);
    _links[b]?.remove(a);
    _nodes[a]?._emit(MeshPeerDisconnectedEvent(b));
    _nodes[b]?._emit(MeshPeerDisconnectedEvent(a));
  }

  Set<String> neighborsOf(String a) => _links[a] ?? const <String>{};
}

class _InMemoryMeshNode implements MeshTransport {
  _InMemoryMeshNode(this._bus, this.address);

  final InMemoryMeshBus _bus;
  final String address;
  final StreamController<MeshTransportEvent> _controller =
      StreamController<MeshTransportEvent>.broadcast();

  bool _started = false;

  @override
  Stream<MeshTransportEvent> get events => _controller.stream;

  @override
  BleAdapterState get currentAdapterState =>
      _started ? BleAdapterState.poweredOn : BleAdapterState.poweredOff;

  @override
  Set<String> get connectedAddresses =>
      _started ? Set<String>.unmodifiable(_bus.neighborsOf(address)) : const <String>{};

  void _emit(MeshTransportEvent event) {
    if (!_controller.isClosed) {
      _controller.add(event);
    }
  }

  @override
  Future<void> start() async {
    _started = true;
    _emit(const MeshAdapterStateEvent(BleAdapterState.poweredOn));
    for (final neighbor in _bus.neighborsOf(address)) {
      final other = _bus._nodes[neighbor];
      if (other != null && other._started) {
        _emit(MeshPeerConnectedEvent(peerAddress: neighbor, rssi: -60));
        other._emit(MeshPeerConnectedEvent(peerAddress: address, rssi: -60));
      }
    }
  }

  @override
  Future<void> stop() async {
    _started = false;
    _emit(const MeshAdapterStateEvent(BleAdapterState.poweredOff));
  }

  @override
  Future<void> broadcast(Uint8List packetBytes, {String? excludeAddress}) async {
    if (!_started) return;
    for (final neighbor in _bus.neighborsOf(address).toList()) {
      if (neighbor == excludeAddress) continue;
      final target = _bus._nodes[neighbor];
      if (target != null && target._started) {
        target._emit(
          MeshPacketReceivedEvent(
            fromAddress: address,
            data: Uint8List.fromList(packetBytes),
          ),
        );
      }
    }
  }

  @override
  Future<bool> sendToAddress(String peerAddress, Uint8List packetBytes) async {
    if (!_started) return false;
    if (!_bus.neighborsOf(address).contains(peerAddress)) return false;
    final target = _bus._nodes[peerAddress];
    if (target == null || !target._started) return false;
    target._emit(
      MeshPacketReceivedEvent(
        fromAddress: address,
        data: Uint8List.fromList(packetBytes),
      ),
    );
    return true;
  }

  @override
  Future<void> configureBle({String? peerIdHex, String? powerMode}) async {}

  @override
  Future<void> dispose() async {
    _started = false;
    await _controller.close();
  }
}
