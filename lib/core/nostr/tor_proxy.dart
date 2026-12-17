import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

enum TorState {
  off,
  starting,
  bootstrapping,
  running,
  stopping,
  error,
}

class TorStatus {
  const TorStatus({
    this.enabled = false,
    this.state = TorState.off,
    this.socksHost = '127.0.0.1',
    this.socksPort = 9050,
    this.bootstrapPercent = 0,
    this.detail = 'Tor off',
  });

  final bool enabled;
  final TorState state;
  final String socksHost;
  final int socksPort;
  final int bootstrapPercent;
  final String detail;

  bool get isReady => enabled && state == TorState.running && socksPort > 0;
}

/// Manages optional Tor anonymity (embedded Android `TorService`, external Orbot/Arti
/// SOCKS5 on 9050/9060, and pure-Dart loopback HTTP-CONNECT -> SOCKS5 tunnel).
class TorController {
  TorController({
    MethodChannel? methodChannel,
    EventChannel? eventChannel,
  }) : _methodChannel =
           methodChannel ?? const MethodChannel('com.shechat.app/tor'),
       _eventChannel =
           eventChannel ?? const EventChannel('com.shechat.app/tor_events');

  final MethodChannel _methodChannel;
  final EventChannel _eventChannel;

  final StreamController<TorStatus> _statusController =
      StreamController<TorStatus>.broadcast();
  StreamSubscription<dynamic>? _sub;
  TorStatus _status = const TorStatus();
  _LoopbackSocks5HttpBridge? _bridge;
  bool _disposed = false;

  Stream<TorStatus> get statusStream => _statusController.stream;
  TorStatus get status => _status;

  Future<TorStatus> enableTor({String host = '127.0.0.1', int? port}) async {
    _update(
      TorStatus(
        enabled: true,
        state: TorState.starting,
        socksHost: host,
        socksPort: port ?? _status.socksPort,
        bootstrapPercent: 5,
        detail: 'Starting Tor circuit...',
      ),
    );

    if (!kIsWeb && Platform.isAndroid) {
      _sub ??= _eventChannel.receiveBroadcastStream().listen(_onNativeEvent);
      try {
        final res = await _methodChannel.invokeMapMethod<String, dynamic>(
          'startTor',
        );
        if (res != null) {
          _applyNativeMap(res, fallbackHost: host);
          if (_status.state == TorState.running ||
              _status.state == TorState.bootstrapping ||
              _status.state == TorState.starting) {
            return _status;
          }
        }
      } catch (_) {
        // Fallback to external Orbot/Arti SOCKS5 probe below.
      }
    }

    for (final candidatePort in <int>[?port, 9050, 9060, 9150]) {
      if (_disposed) return _status;
      final reachable = await probeSocks5Port(host, candidatePort);
      if (_disposed) return _status;
      if (reachable) {
        _update(
          TorStatus(
            enabled: true,
            state: TorState.running,
            socksHost: host,
            socksPort: candidatePort,
            bootstrapPercent: 100,
            detail: 'Connected via SOCKS5 ($host:$candidatePort)',
          ),
        );
        return _status;
      }
    }

    _update(
      TorStatus(
        enabled: false,
        state: TorState.error,
        socksHost: host,
        socksPort: port ?? 9050,
        detail:
            'No local Tor daemon detected on $host:9050/9060/9150. Start Tor/Orbot or Retry.',
      ),
    );
    return _status;
  }

  Future<TorStatus> disableTor() async {
    await _closeBridge();
    if (!kIsWeb && Platform.isAndroid) {
      try {
        await _methodChannel.invokeMethod<void>('stopTor');
      } catch (_) {}
    }
    const next = TorStatus(
      enabled: false,
      state: TorState.off,
      bootstrapPercent: 0,
      detail: 'Tor disabled',
    );
    _update(next);
    return next;
  }

  Future<HttpClient> createHttpClient({
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final client = HttpClient()..connectionTimeout = timeout;
    if (_status.isReady) {
      final bridge = await _ensureBridge(_status.socksHost, _status.socksPort);
      client.findProxy = (_) => 'PROXY 127.0.0.1:${bridge.port}';
    }
    return client;
  }

  Future<WebSocketChannel> connectWebSocket(
    Uri uri, {
    required String socksHost,
    required int socksPort,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final bridge = await _ensureBridge(socksHost, socksPort);
    final client = HttpClient()
      ..connectionTimeout = timeout
      ..findProxy = (_) => 'PROXY 127.0.0.1:${bridge.port}';
    try {
      final ws = await WebSocket.connect(
        uri.toString(),
        customClient: client,
      ).timeout(timeout);
      return IOWebSocketChannel(ws);
    } catch (_) {
      client.close(force: true);
      rethrow;
    }
  }

  Future<_LoopbackSocks5HttpBridge> _ensureBridge(
    String socksHost,
    int socksPort,
  ) async {
    final existing = _bridge;
    if (existing != null &&
        existing.socksHost == socksHost &&
        existing.socksPort == socksPort) {
      return existing;
    }
    await _closeBridge();
    final created = await _LoopbackSocks5HttpBridge.start(
      socksHost: socksHost,
      socksPort: socksPort,
    );
    _bridge = created;
    return created;
  }

  Future<void> _closeBridge() async {
    final existing = _bridge;
    _bridge = null;
    if (existing != null) {
      await existing.close();
    }
  }

  void _onNativeEvent(dynamic raw) {
    if (raw is Map) {
      _applyNativeMap(Map<String, dynamic>.from(raw), fallbackHost: '127.0.0.1');
    }
  }

  void _applyNativeMap(
    Map<String, dynamic> map, {
    required String fallbackHost,
  }) {
    final stateName = (map['state'] as String? ?? 'off').toLowerCase();
    final port = (map['socksPort'] as num?)?.toInt() ?? 9050;
    final pct = (map['bootstrapPercent'] as num?)?.toInt() ?? 0;
    final msg = map['detail'] as String? ?? 'Tor $stateName';
    final state = switch (stateName) {
      'running' => TorState.running,
      'bootstrapping' => TorState.bootstrapping,
      'starting' => TorState.starting,
      'stopping' => TorState.stopping,
      'error' => TorState.error,
      _ => TorState.off,
    };
    _update(
      TorStatus(
        enabled: state == TorState.running ||
            state == TorState.bootstrapping ||
            state == TorState.starting,
        state: state,
        socksHost: fallbackHost,
        socksPort: port,
        bootstrapPercent: pct,
        detail: msg,
      ),
    );
  }

  void _update(TorStatus next) {
    _status = next;
    if (!_disposed && !_statusController.isClosed) {
      _statusController.add(next);
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    await _closeBridge();
    await _sub?.cancel();
    await _statusController.close();
  }

  static Future<bool> probeSocks5Port(String host, int port) async {
    try {
      final s = await Socket.connect(
        host,
        port,
        timeout: const Duration(milliseconds: 900),
      );
      s.destroy();
      return true;
    } catch (_) {
      return false;
    }
  }
}

/// Loopback HTTP `CONNECT` proxy that forwards every TCP stream through SOCKS5
/// using domain resolution inside the SOCKS5 daemon (`ATYP = 0x03`, zero DNS leak).
class _LoopbackSocks5HttpBridge {
  _LoopbackSocks5HttpBridge._({
    required this.socksHost,
    required this.socksPort,
    required ServerSocket server,
  }) : _server = server,
       port = server.port;

  final String socksHost;
  final int socksPort;
  final ServerSocket _server;
  final int port;
  bool _closed = false;

  static Future<_LoopbackSocks5HttpBridge> start({
    required String socksHost,
    required int socksPort,
  }) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final bridge = _LoopbackSocks5HttpBridge._(
      socksHost: socksHost,
      socksPort: socksPort,
      server: server,
    );
    unawaited(bridge._serve());
    return bridge;
  }

  Future<void> _serve() async {
    await for (final client in _server) {
      if (_closed) {
        client.destroy();
        break;
      }
      unawaited(_handleClient(client));
    }
  }

  Future<void> _handleClient(Socket client) async {
    Socket? socks;
    try {
      final clientChunks = <int>[];
      final headerDone = Completer<int>();
      final clientSub = client.listen(
        (data) {
          if (!headerDone.isCompleted) {
            clientChunks.addAll(data);
            final endIdx = _indexOfHeaderEnd(clientChunks);
            if (endIdx >= 0) {
              headerDone.complete(endIdx);
            } else if (clientChunks.length > 8192) {
              headerDone.completeError(const SocketException('Oversized CONNECT header'));
            }
          } else {
            socks?.add(data);
          }
        },
        onError: (_) {
          socks?.destroy();
          client.destroy();
        },
        onDone: () {
          socks?.close();
        },
      );

      final headerEnd = await headerDone.future.timeout(const Duration(seconds: 5));
      final headerStr = ascii.decode(
        clientChunks.sublist(0, headerEnd),
        allowInvalid: true,
      );
      final leftoverFromClient = clientChunks.sublist(headerEnd + 4);

      final firstLine = headerStr.split('\r\n').first;
      final parts = firstLine.split(' ');
      if (parts.length < 2 || parts[0].toUpperCase() != 'CONNECT') {
        client.add(ascii.encode('HTTP/1.1 405 Method Not Allowed\r\n\r\n'));
        await client.close();
        await clientSub.cancel();
        return;
      }

      final hostPort = parts[1];
      final colonIdx = hostPort.lastIndexOf(':');
      final targetHost = colonIdx > 0 ? hostPort.substring(0, colonIdx) : hostPort;
      final targetPort = colonIdx > 0
          ? (int.tryParse(hostPort.substring(colonIdx + 1)) ?? 443)
          : 443;

      socks = await Socket.connect(
        socksHost,
        socksPort,
        timeout: const Duration(seconds: 10),
      );
      final socksBuf = <int>[];
      final socksIterCompleter = Completer<void>();
      var tunnelEstablished = false;

      socks.listen(
        (data) {
          if (!tunnelEstablished) {
            socksBuf.addAll(data);
            if (!socksIterCompleter.isCompleted) {
              socksIterCompleter.complete();
            }
          } else {
            client.add(data);
          }
        },
        onError: (_) => client.destroy(),
        onDone: () => client.close(),
      );

      Future<List<int>> readSocks(int n) async {
        final deadline = DateTime.now().add(const Duration(seconds: 10));
        while (socksBuf.length < n) {
          final remaining = deadline.difference(DateTime.now());
          if (remaining <= Duration.zero) {
            throw const SocketException('SOCKS5 handshake timeout');
          }
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        final out = socksBuf.sublist(0, n);
        socksBuf.removeRange(0, n);
        return out;
      }

      // SOCKS5 Greeting
      socks.add(const <int>[0x05, 0x01, 0x00]);
      final greet = await readSocks(2);
      if (greet[0] != 0x05 || greet[1] != 0x00) {
        throw const SocketException('SOCKS5 method rejected');
      }

      // SOCKS5 CONNECT (ATYP=0x03 domain name -> zero DNS leak)
      final hostBytes = utf8.encode(targetHost);
      socks.add(<int>[
        0x05,
        0x01,
        0x00,
        0x03,
        hostBytes.length,
        ...hostBytes,
        (targetPort >> 8) & 0xFF,
        targetPort & 0xFF,
      ]);

      final repHead = await readSocks(4);
      if (repHead[0] != 0x05 || repHead[1] != 0x00) {
        throw SocketException('SOCKS5 CONNECT failed code=${repHead[1]}');
      }
      switch (repHead[3]) {
        case 0x01:
          await readSocks(4 + 2);
        case 0x03:
          final domLen = (await readSocks(1))[0];
          await readSocks(domLen + 2);
        case 0x04:
          await readSocks(16 + 2);
        default:
          throw const SocketException('Unsupported SOCKS5 ATYP');
      }

      tunnelEstablished = true;
      client.add(ascii.encode('HTTP/1.1 200 Connection Established\r\n\r\n'));
      if (socksBuf.isNotEmpty) {
        client.add(socksBuf.toList());
        socksBuf.clear();
      }
      if (leftoverFromClient.isNotEmpty) {
        socks.add(leftoverFromClient);
      }
    } catch (_) {
      socks?.destroy();
      client.destroy();
    }
  }

  static int _indexOfHeaderEnd(List<int> bytes) {
    for (var i = 0; i <= bytes.length - 4; i++) {
      if (bytes[i] == 13 &&
          bytes[i + 1] == 10 &&
          bytes[i + 2] == 13 &&
          bytes[i + 3] == 10) {
        return i;
      }
    }
    return -1;
  }

  Future<void> close() async {
    _closed = true;
    await _server.close();
  }
}
