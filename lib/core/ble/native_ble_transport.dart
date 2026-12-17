import 'dart:async';

import 'package:flutter/services.dart';

import '../mesh/mesh_transport.dart';

/// Bridges Dart's [MeshTransport] interface to native Android (`BleMeshManager.kt`),
/// Apple (`BleMeshManager.swift`), Windows, and Linux dual-role BLE GATT services.
class NativeBleTransport implements MeshTransport {
  NativeBleTransport({
    MethodChannel? methodChannel,
    EventChannel? eventChannel,
  }) : _methodChannel =
           methodChannel ?? const MethodChannel('com.shechat.app/ble_mesh'),
       _eventChannel =
           eventChannel ?? const EventChannel('com.shechat.app/ble_mesh_events');

  final MethodChannel _methodChannel;
  final EventChannel _eventChannel;

  final StreamController<MeshTransportEvent> _controller =
      StreamController<MeshTransportEvent>.broadcast();
  final Set<String> _connectedAddresses = <String>{};

  StreamSubscription<dynamic>? _nativeSub;
  BleAdapterState _adapterState = BleAdapterState.unknown;
  bool _disposed = false;

  @override
  Stream<MeshTransportEvent> get events => _controller.stream;

  @override
  BleAdapterState get currentAdapterState => _adapterState;

  @override
  Set<String> get connectedAddresses => Set<String>.unmodifiable(_connectedAddresses);

  @override
  Future<void> start() async {
    if (_disposed) return;
    _nativeSub ??= _eventChannel.receiveBroadcastStream().listen(
      _onNativeEvent,
      onError: (_) {
        _adapterState = BleAdapterState.unsupported;
        _emit(const MeshAdapterStateEvent(BleAdapterState.unsupported));
      },
    );
    try {
      final result = await _methodChannel.invokeMethod<String>('startMesh');
      if (result != null) {
        _adapterState = _parseAdapterState(result);
        _emit(MeshAdapterStateEvent(_adapterState));
      }
    } on PlatformException catch (e) {
      if (e.code == 'UNAUTHORIZED') {
        _adapterState = BleAdapterState.unauthorized;
      } else if (e.code == 'POWERED_OFF') {
        _adapterState = BleAdapterState.poweredOff;
      } else {
        _adapterState = BleAdapterState.unsupported;
      }
      _emit(MeshAdapterStateEvent(_adapterState));
    } on MissingPluginException {
      _adapterState = BleAdapterState.unsupported;
      _emit(const MeshAdapterStateEvent(BleAdapterState.unsupported));
    }
  }

  @override
  Future<void> stop() async {
    _connectedAddresses.clear();
    try {
      await _methodChannel.invokeMethod<void>('stopMesh');
    } catch (_) {}
  }

  @override
  Future<void> broadcast(Uint8List packetBytes, {String? excludeAddress}) async {
    if (_disposed) return;
    try {
      await _methodChannel.invokeMethod<void>('broadcastPacket', <String, dynamic>{
        'data': packetBytes,
        'excludeAddress': ?excludeAddress,
      });
    } catch (_) {
      // Ignore if BLE adapter is off/unavailable; router keeps store-and-forward queue.
    }
  }

  @override
  Future<bool> sendToAddress(String peerAddress, Uint8List packetBytes) async {
    if (_disposed) return false;
    try {
      final sent = await _methodChannel.invokeMethod<bool>(
        'sendPacketToPeer',
        <String, dynamic>{
          'address': peerAddress,
          'data': packetBytes,
        },
      );
      return sent ?? false;
    } catch (_) {
      return false;
    }
  }

  void _onNativeEvent(dynamic raw) {
    if (_disposed || raw is! Map) return;
    final eventName = raw['event'] as String?;
    switch (eventName) {
      case 'stateChanged':
        final state = _parseAdapterState(raw['state'] as String? ?? 'unknown');
        _adapterState = state;
        if (state != BleAdapterState.poweredOn) {
          _connectedAddresses.clear();
        }
        _emit(MeshAdapterStateEvent(state));
      case 'peerConnected':
        final addr = raw['peerAddress'] as String?;
        final rssi = (raw['rssi'] as num?)?.toInt();
        if (addr != null && addr.isNotEmpty) {
          _connectedAddresses.add(addr);
          _emit(MeshPeerConnectedEvent(peerAddress: addr, rssi: rssi));
        }
      case 'peerDisconnected':
        final addr = raw['peerAddress'] as String?;
        if (addr != null) {
          _connectedAddresses.remove(addr);
          _emit(MeshPeerDisconnectedEvent(addr));
        }
      case 'packetReceived':
        final addr = raw['peerAddress'] as String?;
        final data = raw['data'];
        if (addr != null && data is Uint8List) {
          _emit(MeshPacketReceivedEvent(fromAddress: addr, data: data));
        }
    }
  }

  void _emit(MeshTransportEvent event) {
    if (!_controller.isClosed) {
      _controller.add(event);
    }
  }

  static BleAdapterState _parseAdapterState(String value) {
    switch (value) {
      case 'poweredOn':
        return BleAdapterState.poweredOn;
      case 'poweredOff':
        return BleAdapterState.poweredOff;
      case 'unauthorized':
        return BleAdapterState.unauthorized;
      case 'unsupported':
        return BleAdapterState.unsupported;
      default:
        return BleAdapterState.unknown;
    }
  }

  @override
  Future<void> configureBle({String? peerIdHex, String? powerMode}) async {
    if (_disposed) return;
    try {
      await _methodChannel.invokeMethod<void>('configureBle', <String, dynamic>{
        'peerIdHex': ?peerIdHex,
        'powerMode': ?powerMode,
      });
    } catch (_) {
      // Optional native tuning hook (safe on desktop/unsupported hosts).
    }
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    await stop();
    await _nativeSub?.cancel();
    await _controller.close();
  }
}
