import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:bip340/bip340.dart' as bip340;
import 'package:convert/convert.dart';
import 'package:crypto/crypto.dart' as dart_crypto;
import 'package:flutter/services.dart' show rootBundle;
import 'package:web_socket_channel/web_socket_channel.dart';

import '../crypto/identity_keys.dart';
import '../protocol/packet_codec.dart';
import 'geohash.dart';
import 'nip13_pow.dart';
import 'nip44.dart';
import 'tor_proxy.dart';

/// Standard Nostr event with canonical NIP-01 ID and BIP-340 Schnorr signature.
class NostrEvent {
  NostrEvent({
    required this.id,
    required this.pubkey,
    required this.createdAt,
    required this.kind,
    required this.tags,
    required this.content,
    required this.sig,
  });

  final String id;
  final String pubkey;
  final int createdAt;
  final int kind;
  final List<List<String>> tags;
  final String content;
  final String sig;

  static String computeId({
    required String pubkey,
    required int createdAt,
    required int kind,
    required List<List<String>> tags,
    required String content,
  }) {
    final serialized = jsonEncode(<dynamic>[0, pubkey, createdAt, kind, tags, content]);
    final digest = dart_crypto.sha256.convert(utf8.encode(serialized));
    return hex.encode(digest.bytes);
  }

  static NostrEvent createSigned({
    required String privateKeyHex,
    required int kind,
    required List<List<String>> tags,
    required String content,
    int? createdAt,
  }) {
    final pubkey = bip340.getPublicKey(privateKeyHex);
    final ts = createdAt ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final id = computeId(
      pubkey: pubkey,
      createdAt: ts,
      kind: kind,
      tags: tags,
      content: content,
    );
    final auxBytes = List<int>.generate(32, (_) => _rng.nextInt(256));
    final sig = bip340.sign(privateKeyHex, id, hex.encode(auxBytes));
    return NostrEvent(
      id: id,
      pubkey: pubkey,
      createdAt: ts,
      kind: kind,
      tags: tags,
      content: content,
      sig: sig,
    );
  }

  static final Random _rng = Random.secure();

  bool verify() {
    final expectedId = computeId(
      pubkey: pubkey,
      createdAt: createdAt,
      kind: kind,
      tags: tags,
      content: content,
    );
    if (expectedId != id) return false;
    try {
      return bip340.verify(pubkey, id, sig);
    } catch (_) {
      return false;
    }
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'pubkey': pubkey,
        'created_at': createdAt,
        'kind': kind,
        'tags': tags,
        'content': content,
        'sig': sig,
      };

  static NostrEvent? tryFromJson(Map<String, dynamic> json) {
    try {
      final rawTags = (json['tags'] as List<dynamic>)
          .map((row) => (row as List<dynamic>).map((e) => e.toString()).toList())
          .toList();
      final event = NostrEvent(
        id: json['id'] as String,
        pubkey: json['pubkey'] as String,
        createdAt: (json['created_at'] as num).toInt(),
        kind: (json['kind'] as num).toInt(),
        tags: rawTags,
        content: json['content'] as String,
        sig: json['sig'] as String,
      );
      return event.verify() ? event : null;
    } catch (_) {
      return null;
    }
  }
}

/// NIP-17 / NIP-59 gift-wrapped private direct message helper.
abstract final class NostrGiftWrap {
  static final Random _rng = Random.secure();

  static Future<NostrEvent> wrapDirectMessage({
    required String senderPrivateKeyHex,
    required String recipientPublicKeyHex,
    required String message,
    String? senderNickname,
  }) async {
    final senderPub = bip340.getPublicKey(senderPrivateKeyHex);
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    // 1. Unsigned rumor (kind 14)
    final rumorTags = <List<String>>[
      <String>['p', recipientPublicKeyHex],
      if (senderNickname != null && senderNickname.isNotEmpty)
        <String>['n', senderNickname],
    ];
    final rumorId = NostrEvent.computeId(
      pubkey: senderPub,
      createdAt: nowSec,
      kind: 14,
      tags: rumorTags,
      content: message,
    );
    final rumor = <String, dynamic>{
      'id': rumorId,
      'pubkey': senderPub,
      'created_at': nowSec,
      'kind': 14,
      'tags': rumorTags,
      'content': message,
    };

    // 2. Seal (kind 13) encrypted with sender -> recipient conversation key
    final sealConvKey = await Nip44.getConversationKey(
      senderPrivateKeyHex,
      recipientPublicKeyHex,
    );
    final sealContent = await Nip44.encrypt(jsonEncode(rumor), sealConvKey);
    final sealEvent = NostrEvent.createSigned(
      privateKeyHex: senderPrivateKeyHex,
      kind: 13,
      tags: const <List<String>>[],
      content: sealContent,
      createdAt: _fuzzedTimestamp(nowSec),
    );

    // 3. Gift wrap (kind 1059) using ephemeral random keypair
    final ephPriv = _generateSecp256k1PrivateKeyHex();
    final wrapConvKey = await Nip44.getConversationKey(
      ephPriv,
      recipientPublicKeyHex,
    );
    final wrapContent = await Nip44.encrypt(
      jsonEncode(sealEvent.toJson()),
      wrapConvKey,
    );
    return NostrEvent.createSigned(
      privateKeyHex: ephPriv,
      kind: 1059,
      tags: <List<String>>[
        <String>['p', recipientPublicKeyHex],
      ],
      content: wrapContent,
      createdAt: _fuzzedTimestamp(nowSec),
    );
  }

  static Future<({String senderPubkey, String? nickname, String content, int createdAt})?>
      unwrapDirectMessage({
    required String recipientPrivateKeyHex,
    required NostrEvent giftWrapEvent,
  }) async {
    if (giftWrapEvent.kind != 1059 || !giftWrapEvent.verify()) return null;
    try {
      final wrapConvKey = await Nip44.getConversationKey(
        recipientPrivateKeyHex,
        giftWrapEvent.pubkey,
      );
      final sealJsonStr = await Nip44.decrypt(giftWrapEvent.content, wrapConvKey);
      final sealEvent = NostrEvent.tryFromJson(
        jsonDecode(sealJsonStr) as Map<String, dynamic>,
      );
      if (sealEvent == null || sealEvent.kind != 13) return null;

      final sealConvKey = await Nip44.getConversationKey(
        recipientPrivateKeyHex,
        sealEvent.pubkey,
      );
      final rumorStr = await Nip44.decrypt(sealEvent.content, sealConvKey);
      final rumor = jsonDecode(rumorStr) as Map<String, dynamic>;
      if ((rumor['kind'] as num?)?.toInt() != 14) return null;
      if (rumor['pubkey'] != sealEvent.pubkey) return null;

      String? nick;
      final tags = rumor['tags'] as List<dynamic>? ?? const <dynamic>[];
      for (final tag in tags) {
        if (tag is List<dynamic> && tag.length >= 2 && tag[0] == 'n') {
          nick = tag[1].toString();
        }
      }
      return (
        senderPubkey: sealEvent.pubkey,
        nickname: nick,
        content: rumor['content'] as String,
        createdAt: (rumor['created_at'] as num).toInt(),
      );
    } catch (_) {
      return null;
    }
  }

  static int _fuzzedTimestamp(int baseSec) {
    // Fuzz up to 48 hours in the past per NIP-59 metadata obfuscation.
    final jitter = _rng.nextInt(48 * 3600);
    return baseSec - jitter;
  }

  static String _generateSecp256k1PrivateKeyHex() {
    while (true) {
      final bytes = List<int>.generate(32, (_) => _rng.nextInt(256));
      final candidate = hex.encode(bytes);
      if (PeerIdentity.isValidSecp256k1PrivateKey(candidate)) {
        return candidate;
      }
    }
  }
}

/// Geographic relay entry from `assets/nostr_relays.csv`.
class RelayDirectoryEntry {
  const RelayDirectoryEntry({
    required this.url,
    required this.latitude,
    required this.longitude,
  });

  final String url;
  final double latitude;
  final double longitude;
}

/// Geographic 346-relay directory with Haversine nearest-by-geohash lookup
/// for worldwide reach without central bottlenecks.
class RelayDirectory {
  RelayDirectory._();

  static const List<String> defaultGlobalRelays = <String>[
    'wss://bitchat.nostr1.com',
    'wss://relay.damus.io',
    'wss://nos.lol',
    'wss://relay.primal.net',
    'wss://relay.nostr.band',
  ];

  static List<RelayDirectoryEntry>? _cachedEntries;

  static Future<List<RelayDirectoryEntry>> loadRelays() async {
    if (_cachedEntries != null) return _cachedEntries!;
    try {
      final raw = await rootBundle.loadString('assets/nostr_relays.csv');
      final parsed = parseCsv(raw);
      if (parsed.isNotEmpty) {
        _cachedEntries = parsed;
        return parsed;
      }
    } catch (_) {
      // Asset bundle unavailable in pure headless unit test VM; use core list.
    }
    _cachedEntries = defaultGlobalRelays
        .map((u) => RelayDirectoryEntry(url: u, latitude: 40.71, longitude: -74.0))
        .toList(growable: false);
    return _cachedEntries!;
  }

  static List<RelayDirectoryEntry> parseCsv(String csv) {
    final entries = <RelayDirectoryEntry>[];
    final lines = const LineSplitter().convert(csv);
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i].trim();
      if (line.isEmpty) continue;
      final parts = line.split(',');
      if (parts.length < 3) continue;
      final host = parts[0].trim();
      if (host.toLowerCase().startsWith('relay url') || host.isEmpty) continue;
      final lat = double.tryParse(parts[1].trim());
      final lon = double.tryParse(parts[2].trim());
      if (lat == null || lon == null) continue;
      final url = host.startsWith('ws://') || host.startsWith('wss://')
          ? host
          : 'wss://$host';
      entries.add(RelayDirectoryEntry(url: url, latitude: lat, longitude: lon));
    }
    return entries;
  }

  static Future<List<String>> closestRelaysForGeohash(
    String geohash, {
    int count = 5,
  }) async {
    final entries = await loadRelays();
    if (!Geohash.isValid(geohash)) {
      return defaultGlobalRelays.take(count).toList(growable: false);
    }
    final center = Geohash.decodeCenter(geohash);
    final sorted = entries.toList(growable: true)
      ..sort(
        (a, b) => _haversineKm(center.latitude, center.longitude, a.latitude, a.longitude)
            .compareTo(
              _haversineKm(center.latitude, center.longitude, b.latitude, b.longitude),
            ),
      );
    final out = <String>[];
    final seen = <String>{};
    for (final item in sorted) {
      if (seen.add(item.url)) {
        out.add(item.url);
        if (out.length >= count) break;
      }
    }
    return out;
  }

  static double _haversineKm(
    double lat1,
    double lon1,
    double lat2,
    double lon2,
  ) {
    const earthRadiusKm = 6371.0;
    final dLat = _deg2Rad(lat2 - lat1);
    final dLon = _deg2Rad(lon2 - lon1);
    final a =
        sin(dLat / 2) * sin(dLat / 2) +
        cos(_deg2Rad(lat1)) *
            cos(_deg2Rad(lat2)) *
            sin(dLon / 2) *
            sin(dLon / 2);
    return 2 * earthRadiusKm * asin(min(1.0, sqrt(a)));
  }

  static double _deg2Rad(double deg) => deg * (pi / 180.0);
}

/// Wire-compatible Nostr embedded `"bitchat1:..."` encoder & decoder for NIP-17 DMs.
abstract final class NostrEmbeddedWire {
  static const String prefix = 'bitchat1:';

  static String? encodePm({
    required String content,
    required String messageId,
    required String recipientPeerIdHex,
    required String senderPeerIdHex,
  }) {
    final pm = PrivateMessagePacket(messageId: messageId, content: content);
    final tlv = pm.encode();
    if (tlv == null) return null;
    final inner = NoisePayload(type: NoisePayloadType.privateMessage, data: tlv).encode();
    return _wrapPacket(
      inner,
      senderPeerIdHex: senderPeerIdHex,
      recipientPeerIdHex: recipientPeerIdHex,
    );
  }

  static String? encodeAck({
    required NoisePayloadType ackType,
    required String messageId,
    required String recipientPeerIdHex,
    required String senderPeerIdHex,
  }) {
    if (ackType != NoisePayloadType.delivered &&
        ackType != NoisePayloadType.readReceipt) {
      return null;
    }
    final inner = NoisePayload(
      type: ackType,
      data: Uint8List.fromList(utf8.encode(messageId)),
    ).encode();
    return _wrapPacket(
      inner,
      senderPeerIdHex: senderPeerIdHex,
      recipientPeerIdHex: recipientPeerIdHex,
    );
  }

  static String? encodePacket(MeshPacket pkt) {
    try {
      final raw = pkt.encode(padding: false);
      return '$prefix${base64UrlEncode(raw).replaceAll('=', '')}';
    } catch (_) {
      return null;
    }
  }

  static String? _wrapPacket(
    Uint8List noisePayloadBytes, {
    required String senderPeerIdHex,
    required String recipientPeerIdHex,
  }) {
    try {
      final sender = _hex8(senderPeerIdHex);
      final recipient = _hex8(recipientPeerIdHex);
      final pkt = MeshPacket(
        version: noisePayloadBytes.length > 0xFFFF
            ? kMeshProtocolVersionV2
            : kMeshProtocolVersion,
        type: PacketType.noiseEncrypted,
        ttl: 7,
        timestampMs: DateTime.now().millisecondsSinceEpoch,
        senderId: sender,
        recipientId: recipient,
        payload: noisePayloadBytes,
      );
      return encodePacket(pkt);
    } catch (_) {
      return null;
    }
  }

  static MeshPacket? decodePacket(String content) {
    if (!content.startsWith(prefix)) return null;
    final b64 = content.substring(prefix.length).trim();
    if (b64.isEmpty) return null;
    try {
      final padded = base64Url.normalize(b64);
      final raw = Uint8List.fromList(base64Url.decode(padded));
      return MeshPacket.decode(raw);
    } catch (_) {
      return null;
    }
  }

  static ({
    String? senderPeerIdHex,
    NoisePayload payload,
  })? decode(String content) {
    final pkt = decodePacket(content);
    if (pkt == null || pkt.type != PacketType.noiseEncrypted) return null;
    try {
      final np = NoisePayload.decode(pkt.payload);
      if (np == null) return null;
      return (
        senderPeerIdHex: hex.encode(pkt.senderId),
        payload: np,
      );
    } catch (_) {
      return null;
    }
  }

  static Uint8List _hex8(String hexStr) {
    final clean = hexStr.trim().toLowerCase().padRight(16, '0').substring(0, 16);
    return Uint8List.fromList(hex.decode(clean));
  }
}

/// Incoming Nostr message decoded by [NostrRelayPool].
class NostrIncomingMessage {
  const NostrIncomingMessage({
    required this.eventId,
    required this.senderPubkey,
    required this.text,
    required this.timestampMs,
    this.geohash,
    this.nickname,
    this.isPrivateDm = false,
    this.senderPeerIdHex,
    this.ackMessageId,
    this.isReadReceipt = false,
    this.embeddedFilePacketBytes,
    this.embeddedFragmentPacket,
  });

  final String eventId;
  final String senderPubkey;
  final String text;
  final int timestampMs;
  final String? geohash;
  final String? nickname;
  final bool isPrivateDm;
  final String? senderPeerIdHex;
  final String? ackMessageId;
  final bool isReadReceipt;
  final Uint8List? embeddedFilePacketBytes;
  final MeshPacket? embeddedFragmentPacket;
}

typedef WebSocketFactory = WebSocketChannel Function(Uri uri);

/// Lightweight multi-relay Nostr WebSocket client supporting Geohash channels
/// (`kind: 20000`/`kind: 1`), `346`-relay geographic routing, optional Tor SOCKS5,
/// exponential reconnect backoff, and NIP-17/59 gift-wrapped DMs (`kind: 1059`).
class NostrRelayPool {
  NostrRelayPool({
    List<String>? relayUrls,
    WebSocketFactory? socketFactory,
    this._torController,
  }) : relayUrls = (relayUrls ?? RelayDirectory.defaultGlobalRelays).toList(),
       _customSocketFactory = socketFactory;

  final List<String> relayUrls;
  final WebSocketFactory? _customSocketFactory;
  TorController? _torController;
  String? _socksHost;
  int? _socksPort;

  final Map<String, WebSocketChannel> _sockets = <String, WebSocketChannel>{};
  final Map<String, StreamSubscription<dynamic>> _subs =
      <String, StreamSubscription<dynamic>>{};
  final Map<String, int> _reconnectAttempts = <String, int>{};
  final Map<String, Timer> _reconnectTimers = <String, Timer>{};
  final Set<String> _seenEventIds = <String>{};
  final Set<String> _subscribedGeohashes = <String>{};
  final Set<String> _activeRelayUrls = <String>{};

  final StreamController<NostrIncomingMessage> _incomingController =
      StreamController<NostrIncomingMessage>.broadcast();
  final StreamController<int> _connectedCountController =
      StreamController<int>.broadcast();

  String? _privateKeyHex;
  String? _publicKeyHex;
  bool _stayConnected = false;
  bool _disposed = false;
  int powDifficulty = 0;
  int minIncomingPowDifficulty = 0;

  Stream<NostrIncomingMessage> get messages => _incomingController.stream;
  Stream<int> get connectedCountStream => _connectedCountController.stream;
  int get connectedRelayCount => _sockets.length;
  bool get isTorProxyActive => _socksHost != null && (_socksPort ?? 0) > 0;
  List<String> get activeGeohashes => _subscribedGeohashes.toList(growable: false);
  List<String> get connectedRelayUrls => _sockets.keys.toList(growable: false);

  void configureTorProxy({
    TorController? torController,
    String? socksHost,
    int? socksPort,
  }) {
    if (torController != null) _torController = torController;
    _socksHost = socksHost;
    _socksPort = socksPort;
  }

  Future<void> connect({
    required String privateKeyHex,
    required String publicKeyHex,
  }) async {
    _privateKeyHex = privateKeyHex;
    _publicKeyHex = publicKeyHex;
    if (_disposed) return;

    await disconnect();
    _stayConnected = true;
    _activeRelayUrls
      ..clear()
      ..addAll(relayUrls);
    await Future.wait(_activeRelayUrls.map(_connectSingle));
  }

  Future<void> _connectSingle(String url) async {
    if (_disposed || !_stayConnected) return;
    _reconnectTimers.remove(url)?.cancel();
    WebSocketChannel? channel;
    try {
      final uri = Uri.parse(url);
      if (_customSocketFactory != null) {
        channel = _customSocketFactory(uri);
      } else if (_torController != null &&
          _socksHost != null &&
          (_socksPort ?? 0) > 0) {
        channel = await _torController!.connectWebSocket(
          uri,
          socksHost: _socksHost!,
          socksPort: _socksPort!,
        );
      } else {
        channel = WebSocketChannel.connect(uri);
      }
      _subs[url] = channel.stream.listen(
        (dynamic frame) => _handleFrame(frame),
        onError: (_) => _dropRelay(url),
        onDone: () => _dropRelay(url),
        cancelOnError: true,
      );
      await channel.ready.timeout(const Duration(seconds: 8));
      if (_disposed || !_stayConnected) {
        await channel.sink.close();
        _subs.remove(url)?.cancel();
        return;
      }
      _reconnectAttempts[url] = 0;
      _sockets[url] = channel;
      _connectedCountController.add(_sockets.length);
      _sendSubscriptions(channel);
    } catch (_) {
      _subs.remove(url)?.cancel();
      try {
        await channel?.sink.close();
      } catch (_) {}
      _dropRelay(url);
    }
  }

  void _dropRelay(String url) {
    _subs.remove(url)?.cancel();
    _sockets.remove(url);
    if (!_disposed) {
      _connectedCountController.add(_sockets.length);
    }
    if (_stayConnected && !_disposed && _activeRelayUrls.contains(url)) {
      final attempt = (_reconnectAttempts[url] ?? 0) + 1;
      _reconnectAttempts[url] = attempt;
      final delaySec = min(30, 1 << min(attempt, 4)); // 2s, 4s, 8s, 16s, 30s
      _reconnectTimers[url]?.cancel();
      _reconnectTimers[url] = Timer(
        Duration(seconds: delaySec),
        () => unawaited(_connectSingle(url)),
      );
    }
  }

  void subscribeGeohash(String geohash) {
    final clean = geohash.trim().toLowerCase();
    if (clean.isEmpty) return;
    if (_subscribedGeohashes.add(clean)) {
      for (final socket in _sockets.values) {
        _sendGeoSub(socket, clean);
      }
      if (_stayConnected && _customSocketFactory == null) {
        unawaited(_attachRegionalRelaysForGeohash(clean));
      }
    }
  }

  Future<void> _attachRegionalRelaysForGeohash(String geohash) async {
    final regional = await RelayDirectory.closestRelaysForGeohash(
      geohash,
      count: 3,
    );
    for (final url in regional) {
      if (_disposed || !_stayConnected) return;
      if (_activeRelayUrls.length < 10 && _activeRelayUrls.add(url)) {
        unawaited(_connectSingle(url));
      }
    }
  }

  void unsubscribeGeohash(String geohash) {
    final clean = geohash.trim().toLowerCase();
    if (_subscribedGeohashes.remove(clean)) {
      for (final socket in _sockets.values) {
        _safeSend(socket, jsonEncode(<dynamic>['CLOSE', 'geo-$clean']));
      }
    }
  }

  void clearGeohashSubscriptions() {
    for (final geo in _subscribedGeohashes.toList(growable: false)) {
      for (final socket in _sockets.values) {
        _safeSend(socket, jsonEncode(<dynamic>['CLOSE', 'geo-$geo']));
      }
    }
    _subscribedGeohashes.clear();
  }

  Future<bool> publishGeohashMessage({
    required String geohash,
    required String text,
    required String nickname,
    int? powDifficulty,
  }) async {
    final priv = _privateKeyHex;
    if (priv == null || _sockets.isEmpty) return false;
    final targetPow = (powDifficulty ?? this.powDifficulty).clamp(0, 16);
    final event = await Nip13Pow.mineSignedEvent(
      privateKeyHex: priv,
      publicKeyHex: _publicKeyHex ?? bip340.getPublicKey(priv),
      kind: 20000,
      baseTags: <List<String>>[
        <String>['g', geohash.trim().toLowerCase()],
        <String>['n', nickname],
      ],
      content: text,
      targetDifficulty: targetPow,
    );
    if (_disposed || _sockets.isEmpty) return false;
    _seenEventIds.add(event.id);
    _broadcastEvent(event);
    return true;
  }

  Future<bool> publishPrivateDm({
    required String recipientPublicKeyHex,
    required String text,
    required String nickname,
    String? recipientPeerIdHex,
    String? senderPeerIdHex,
    String? messageId,
  }) async {
    final priv = _privateKeyHex;
    if (priv == null || _sockets.isEmpty) return false;

    var payloadText = text;
    if (recipientPeerIdHex != null &&
        senderPeerIdHex != null &&
        messageId != null &&
        utf8.encode(text).length <= 240) {
      payloadText =
          NostrEmbeddedWire.encodePm(
            content: text,
            messageId: messageId,
            recipientPeerIdHex: recipientPeerIdHex,
            senderPeerIdHex: senderPeerIdHex,
          ) ??
          text;
    }

    final wrapped = await NostrGiftWrap.wrapDirectMessage(
      senderPrivateKeyHex: priv,
      recipientPublicKeyHex: recipientPublicKeyHex,
      message: payloadText,
      senderNickname: nickname,
    );
    _seenEventIds.add(wrapped.id);
    _broadcastEvent(wrapped);
    return true;
  }

  static const int kMaxNostrMediaBytes = 256 * 1024;
  static const int _nostrChunkLimit = 22000;

  /// Sends a `MeshFilePacket` (photo, voice note, document <= 256 KB) over
  /// NIP-17 Gift-Wrapped Nostr DMs, chunking via `PacketType.fragment` if needed.
  Future<bool> publishPrivateFile({
    required String recipientPublicKeyHex,
    required Uint8List filePacketBytes,
    required String nickname,
    required String recipientPeerIdHex,
    required String senderPeerIdHex,
  }) async {
    final priv = _privateKeyHex;
    if (priv == null || _sockets.isEmpty) return false;
    if (filePacketBytes.length > kMaxNostrMediaBytes + 1024) return false;

    final innerPayload = NoisePayload(
      type: NoisePayloadType.fileTransfer,
      data: filePacketBytes,
    ).encode();
    final fullPacket = MeshPacket(
      version: kMeshProtocolVersionV2,
      type: PacketType.noiseEncrypted,
      ttl: 7,
      timestampMs: DateTime.now().millisecondsSinceEpoch,
      senderId: NostrEmbeddedWire._hex8(senderPeerIdHex),
      recipientId: NostrEmbeddedWire._hex8(recipientPeerIdHex),
      payload: innerPayload,
    );

    final chunks = FragmentManager.createFragments(
      fullPacket,
      maxFragments: 32,
      fragmentSizeLimit: _nostrChunkLimit,
    );
    if (chunks.isEmpty) return false;

    for (var i = 0; i < chunks.length; i++) {
      final encoded = NostrEmbeddedWire.encodePacket(chunks[i]);
      if (encoded == null) return false;
      final wrapped = await NostrGiftWrap.wrapDirectMessage(
        senderPrivateKeyHex: priv,
        recipientPublicKeyHex: recipientPublicKeyHex,
        message: encoded,
        senderNickname: nickname,
      );
      _seenEventIds.add(wrapped.id);
      _broadcastEvent(wrapped);
      if (i + 1 < chunks.length) {
        await Future<void>.delayed(const Duration(milliseconds: 90));
      }
    }
    return true;
  }

  /// Publishes a `MeshFilePacket` (<= 256 KB) to a public Geohash `#geo-...` room.
  Future<bool> publishGeohashMedia({
    required String geohash,
    required Uint8List filePacketBytes,
    required String senderPeerIdHex,
    required String nickname,
    int? powDifficulty,
  }) async {
    final priv = _privateKeyHex;
    if (priv == null || _sockets.isEmpty) return false;
    if (filePacketBytes.length > kMaxNostrMediaBytes + 1024) return false;

    final fullPacket = MeshPacket(
      version: kMeshProtocolVersionV2,
      type: PacketType.fileTransfer,
      ttl: 7,
      timestampMs: DateTime.now().millisecondsSinceEpoch,
      senderId: NostrEmbeddedWire._hex8(senderPeerIdHex),
      recipientId: kBroadcastRecipientBytes,
      payload: filePacketBytes,
    );
    final chunks = FragmentManager.createFragments(
      fullPacket,
      maxFragments: 32,
      fragmentSizeLimit: _nostrChunkLimit,
    );
    if (chunks.isEmpty) return false;

    final cleanGeo = geohash.trim().toLowerCase();
    final targetPow = (powDifficulty ?? this.powDifficulty).clamp(0, 16);
    final pub = _publicKeyHex ?? bip340.getPublicKey(priv);
    for (var i = 0; i < chunks.length; i++) {
      final encoded = NostrEmbeddedWire.encodePacket(chunks[i]);
      if (encoded == null) return false;
      final event = await Nip13Pow.mineSignedEvent(
        privateKeyHex: priv,
        publicKeyHex: pub,
        kind: 20000,
        baseTags: <List<String>>[
          <String>['g', cleanGeo],
          <String>['n', nickname],
        ],
        content: encoded,
        targetDifficulty: targetPow,
      );
      if (_disposed || _sockets.isEmpty) return false;
      _seenEventIds.add(event.id);
      _broadcastEvent(event);
      if (i + 1 < chunks.length) {
        await Future<void>.delayed(const Duration(milliseconds: 90));
      }
    }
    return true;
  }

  void _broadcastEvent(NostrEvent event) {
    final msg = jsonEncode(<dynamic>['EVENT', event.toJson()]);
    for (final socket in _sockets.values) {
      _safeSend(socket, msg);
    }
  }

  void _sendSubscriptions(WebSocketChannel channel) {
    final pub = _publicKeyHex;
    if (pub != null) {
      final since = (DateTime.now().millisecondsSinceEpoch ~/ 1000) - (48 * 3600);
      _safeSend(
        channel,
        jsonEncode(<dynamic>[
          'REQ',
          'dm-inbox',
          <String, dynamic>{
            'kinds': <int>[1059],
            '#p': <String>[pub],
            'since': since,
          },
        ]),
      );
    }
    for (final geo in _subscribedGeohashes) {
      _sendGeoSub(channel, geo);
    }
  }

  void _sendGeoSub(WebSocketChannel channel, String geohash) {
    final since = (DateTime.now().millisecondsSinceEpoch ~/ 1000) - 3600;
    _safeSend(
      channel,
      jsonEncode(<dynamic>[
        'REQ',
        'geo-$geohash',
        <String, dynamic>{
          'kinds': <int>[20000, 1],
          '#g': <String>[geohash],
          'since': since,
          'limit': 50,
        },
      ]),
    );
  }

  void _safeSend(WebSocketChannel channel, String data) {
    try {
      channel.sink.add(data);
    } catch (_) {}
  }

  Future<void> _handleFrame(dynamic frame) async {
    if (frame is! String) return;
    try {
      final decoded = jsonDecode(frame);
      if (decoded is! List<dynamic> || decoded.length < 3) return;
      if (decoded[0] != 'EVENT') return;
      final eventMap = decoded[2];
      if (eventMap is! Map<String, dynamic>) return;

      final event = NostrEvent.tryFromJson(eventMap);
      if (event == null) return;
      if (!_seenEventIds.add(event.id)) return;
      if (_seenEventIds.length > 2000) {
        _seenEventIds.remove(_seenEventIds.first);
      }

      if (event.kind == 1059 && _privateKeyHex != null) {
        final unwrapped = await NostrGiftWrap.unwrapDirectMessage(
          recipientPrivateKeyHex: _privateKeyHex!,
          giftWrapEvent: event,
        );
        if (unwrapped == null || _incomingController.isClosed) return;

        final pkt = NostrEmbeddedWire.decodePacket(unwrapped.content);
        if (pkt != null) {
          final senderPeerHex = hex.encode(pkt.senderId);
          if (pkt.type == PacketType.fragment) {
            _incomingController.add(
              NostrIncomingMessage(
                eventId: event.id,
                senderPubkey: unwrapped.senderPubkey,
                text: '',
                timestampMs: unwrapped.createdAt * 1000,
                nickname: unwrapped.nickname,
                isPrivateDm: true,
                senderPeerIdHex: senderPeerHex,
                embeddedFragmentPacket: pkt,
              ),
            );
            return;
          }
          if (pkt.type == PacketType.fileTransfer) {
            _incomingController.add(
              NostrIncomingMessage(
                eventId: event.id,
                senderPubkey: unwrapped.senderPubkey,
                text: '',
                timestampMs: unwrapped.createdAt * 1000,
                nickname: unwrapped.nickname,
                isPrivateDm: true,
                senderPeerIdHex: senderPeerHex,
                embeddedFilePacketBytes: pkt.payload,
              ),
            );
            return;
          }
          final embeddedNp =
              pkt.type == PacketType.noiseEncrypted
                  ? NoisePayload.decode(pkt.payload)
                  : null;
          if (embeddedNp != null) {
            switch (embeddedNp.type) {
              case NoisePayloadType.privateMessage:
                final pm = PrivateMessagePacket.decode(embeddedNp.data);
                if (pm != null) {
                  _incomingController.add(
                    NostrIncomingMessage(
                      eventId: pm.messageId,
                      senderPubkey: unwrapped.senderPubkey,
                      text: pm.content,
                      timestampMs: unwrapped.createdAt * 1000,
                      nickname: unwrapped.nickname,
                      isPrivateDm: true,
                      senderPeerIdHex: senderPeerHex,
                    ),
                  );
                }
              case NoisePayloadType.fileTransfer:
                _incomingController.add(
                  NostrIncomingMessage(
                    eventId: event.id,
                    senderPubkey: unwrapped.senderPubkey,
                    text: '',
                    timestampMs: unwrapped.createdAt * 1000,
                    nickname: unwrapped.nickname,
                    isPrivateDm: true,
                    senderPeerIdHex: senderPeerHex,
                    embeddedFilePacketBytes: embeddedNp.data,
                  ),
                );
              case NoisePayloadType.delivered:
                final ackId = utf8.decode(embeddedNp.data, allowMalformed: true);
                _incomingController.add(
                  NostrIncomingMessage(
                    eventId: event.id,
                    senderPubkey: unwrapped.senderPubkey,
                    text: '',
                    timestampMs: unwrapped.createdAt * 1000,
                    isPrivateDm: true,
                    senderPeerIdHex: senderPeerHex,
                    ackMessageId: ackId,
                  ),
                );
              case NoisePayloadType.readReceipt:
                final ackId = utf8.decode(embeddedNp.data, allowMalformed: true);
                _incomingController.add(
                  NostrIncomingMessage(
                    eventId: event.id,
                    senderPubkey: unwrapped.senderPubkey,
                    text: '',
                    timestampMs: unwrapped.createdAt * 1000,
                    isPrivateDm: true,
                    senderPeerIdHex: senderPeerHex,
                    ackMessageId: ackId,
                    isReadReceipt: true,
                  ),
                );
              default:
                break;
            }
            return;
          }
        }
        if (unwrapped.content.startsWith(NostrEmbeddedWire.prefix)) {
          return;
        }

        _incomingController.add(
          NostrIncomingMessage(
            eventId: event.id,
            senderPubkey: unwrapped.senderPubkey,
            text: unwrapped.content,
            timestampMs: unwrapped.createdAt * 1000,
            nickname: unwrapped.nickname,
            isPrivateDm: true,
          ),
        );
      } else if (event.kind == 20000 || event.kind == 1) {
        if (!Nip13Pow.meetsDifficulty(event, minIncomingPowDifficulty)) {
          return;
        }
        String? geo;
        String? nick;
        for (final tag in event.tags) {
          if (tag.length >= 2 && tag[0] == 'g') geo = tag[1];
          if (tag.length >= 2 && tag[0] == 'n') nick = tag[1];
        }
        if (geo != null && !_incomingController.isClosed) {
          final pkt = NostrEmbeddedWire.decodePacket(event.content);
          if (pkt != null) {
            final senderPeerHex = hex.encode(pkt.senderId);
            if (pkt.type == PacketType.fragment) {
              _incomingController.add(
                NostrIncomingMessage(
                  eventId: event.id,
                  senderPubkey: event.pubkey,
                  text: '',
                  timestampMs: event.createdAt * 1000,
                  geohash: geo,
                  nickname: nick,
                  senderPeerIdHex: senderPeerHex,
                  embeddedFragmentPacket: pkt,
                ),
              );
              return;
            }
            if (pkt.type == PacketType.fileTransfer) {
              _incomingController.add(
                NostrIncomingMessage(
                  eventId: event.id,
                  senderPubkey: event.pubkey,
                  text: '',
                  timestampMs: event.createdAt * 1000,
                  geohash: geo,
                  nickname: nick,
                  senderPeerIdHex: senderPeerHex,
                  embeddedFilePacketBytes: pkt.payload,
                ),
              );
              return;
            }
          }
          if (event.content.startsWith(NostrEmbeddedWire.prefix)) {
            return;
          }
          _incomingController.add(
            NostrIncomingMessage(
              eventId: event.id,
              senderPubkey: event.pubkey,
              text: event.content,
              timestampMs: event.createdAt * 1000,
              geohash: geo,
              nickname: nick,
            ),
          );
        }
      }
    } catch (_) {
      // Drop malformed relay frames cleanly.
    }
  }

  Future<void> disconnect() async {
    _stayConnected = false;
    for (final t in _reconnectTimers.values) {
      t.cancel();
    }
    _reconnectTimers.clear();
    _reconnectAttempts.clear();
    for (final sub in _subs.values) {
      await sub.cancel();
    }
    _subs.clear();
    for (final socket in _sockets.values) {
      try {
        await socket.sink.close();
      } catch (_) {}
    }
    _sockets.clear();
    if (!_disposed) {
      _connectedCountController.add(0);
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    await disconnect();
    await _incomingController.close();
    await _connectedCountController.close();
  }
}
