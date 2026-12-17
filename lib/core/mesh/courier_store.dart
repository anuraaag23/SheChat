import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:convert/convert.dart';
import 'package:crypto/crypto.dart';

/// Represents a known mesh or Nostr peer.
class MeshPeer {
  MeshPeer({
    required this.peerIdHex,
    required this.nickname,
    required this.ed25519PublicKey,
    required this.x25519PublicKey,
    required this.nostrPublicKeyHex,
    this.oneTimePrekey,
    this.bleAddress,
    this.rssi,
    this.isDirectBle = false,
    this.noiseReady = false,
    this.isVerified = false,
    this.isFavorite = false,
    this.theyFavoritedUs = false,
    this.isBlocked = false,
    List<String>? neighbors,
    DateTime? lastSeen,
  }) : neighbors = neighbors ?? <String>[],
       lastSeen = lastSeen ?? DateTime.now();

  final String peerIdHex;
  String nickname;
  final Uint8List ed25519PublicKey;
  final Uint8List x25519PublicKey;
  String nostrPublicKeyHex;
  Uint8List? oneTimePrekey;
  String? bleAddress;
  int? rssi;
  bool isDirectBle;
  bool noiseReady;
  bool isVerified;
  bool isFavorite;
  bool theyFavoritedUs;
  bool isBlocked;
  List<String> neighbors;
  DateTime lastSeen;

  String get shortId => peerIdHex.substring(0, 8).toUpperCase();

  bool get isMutualFavorite => isFavorite && theyFavoritedUs;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'peerIdHex': peerIdHex,
        'nickname': nickname,
        'ed25519Hex': hex.encode(ed25519PublicKey),
        'x25519Hex': hex.encode(x25519PublicKey),
        'nostrPub': nostrPublicKeyHex,
        'prekeyHex': oneTimePrekey == null ? null : hex.encode(oneTimePrekey!),
        'isVerified': isVerified,
        'isFavorite': isFavorite,
        'theyFavoritedUs': theyFavoritedUs,
        'isBlocked': isBlocked,
      };

  static MeshPeer? tryFromJson(Map<String, dynamic> json) {
    try {
      final ed = Uint8List.fromList(hex.decode(json['ed25519Hex'] as String));
      final x = Uint8List.fromList(hex.decode(json['x25519Hex'] as String));
      final preHex = json['prekeyHex'] as String?;
      return MeshPeer(
        peerIdHex: json['peerIdHex'] as String,
        nickname: json['nickname'] as String,
        ed25519PublicKey: ed,
        x25519PublicKey: x,
        nostrPublicKeyHex: json['nostrPub'] as String? ?? '',
        oneTimePrekey: preHex == null ? null : Uint8List.fromList(hex.decode(preHex)),
        isVerified: json['isVerified'] as bool? ?? false,
        isFavorite: json['isFavorite'] as bool? ?? false,
        theyFavoritedUs: json['theyFavoritedUs'] as bool? ?? false,
        isBlocked: json['isBlocked'] as bool? ?? false,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Outbound store-and-forward courier envelope queued for offline delivery.
class CourierEntry {
  CourierEntry({
    required this.messageIdHex,
    required this.recipientIdHex,
    required this.sealedEnvelope,
    required this.createdAtMs,
    this.remainingCopies = 4,
    this.deliveredToCouriers = const <String>{},
  });

  final String messageIdHex;
  final String recipientIdHex;
  final Uint8List sealedEnvelope;
  final int createdAtMs;
  int remainingCopies;
  Set<String> deliveredToCouriers;
}

/// Public message cached for gossip synchronization across intermittently
/// connected BLE mesh clusters.
class GossipChannelRecord {
  GossipChannelRecord({
    required this.packetBytes,
    required this.packetDigestHex,
    required this.timestampMs,
  });

  final Uint8List packetBytes;
  final String packetDigestHex;
  final int timestampMs;
}

/// Manages store-and-forward offline courier packets (spray-and-wait copy budget)
/// and opportunistic public channel gossip history.
class CourierStore {
  CourierStore({
    this.maxOutboxEntries = 200,
    this.maxCourierTransitEntries = 250,
    this.maxGossipHistory = 150,
    this.entryTtl = const Duration(hours: 24),
  });

  final int maxOutboxEntries;
  final int maxCourierTransitEntries;
  final int maxGossipHistory;
  final Duration entryTtl;

  final LinkedHashMap<String, CourierEntry> _outbox =
      LinkedHashMap<String, CourierEntry>();
  final LinkedHashMap<String, CourierEntry> _transit =
      LinkedHashMap<String, CourierEntry>();
  final ListQueue<GossipChannelRecord> _gossip = ListQueue<GossipChannelRecord>();
  final Set<String> _gossipDigests = <String>{};

  List<CourierEntry> get outboxEntries => _outbox.values.toList(growable: false);
  List<CourierEntry> get transitEntries => _transit.values.toList(growable: false);
  List<GossipChannelRecord> get gossipHistory => _gossip.toList(growable: false);

  static String computeDigestHex(Uint8List bytes) {
    return hex.encode(sha256.convert(bytes).bytes);
  }

  /// Stores a sender-originated sealed envelope with copy budget (default 4).
  void enqueueOutbox({
    required String messageIdHex,
    required String recipientIdHex,
    required Uint8List sealedEnvelope,
    int copyBudget = 4,
  }) {
    _evictExpired();
    while (_outbox.length >= maxOutboxEntries) {
      _outbox.remove(_outbox.keys.first);
    }
    _outbox[messageIdHex] = CourierEntry(
      messageIdHex: messageIdHex,
      recipientIdHex: recipientIdHex,
      sealedEnvelope: Uint8List.fromList(sealedEnvelope),
      createdAtMs: DateTime.now().millisecondsSinceEpoch,
      remainingCopies: copyBudget,
      deliveredToCouriers: <String>{},
    );
  }

  /// Stores a relayed sealed envelope for an offline third-party recipient.
  bool storeTransitEnvelope({
    required String messageIdHex,
    required String recipientIdHex,
    required Uint8List sealedEnvelope,
    required int remainingCopies,
  }) {
    _evictExpired();
    if (_transit.containsKey(messageIdHex)) return false;
    while (_transit.length >= maxCourierTransitEntries) {
      _transit.remove(_transit.keys.first);
    }
    _transit[messageIdHex] = CourierEntry(
      messageIdHex: messageIdHex,
      recipientIdHex: recipientIdHex,
      sealedEnvelope: Uint8List.fromList(sealedEnvelope),
      createdAtMs: DateTime.now().millisecondsSinceEpoch,
      remainingCopies: remainingCopies,
      deliveredToCouriers: <String>{},
    );
    return true;
  }

  void markAcked(String messageIdHex) {
    _outbox.remove(messageIdHex);
    _transit.remove(messageIdHex);
  }

  void recordPublicGossip(Uint8List packetBytes, int timestampMs) {
    final digest = computeDigestHex(packetBytes);
    if (!_gossipDigests.add(digest)) return;
    while (_gossip.length >= maxGossipHistory) {
      final oldest = _gossip.removeFirst();
      _gossipDigests.remove(oldest.packetDigestHex);
    }
    _gossip.addLast(
      GossipChannelRecord(
        packetBytes: Uint8List.fromList(packetBytes),
        packetDigestHex: digest,
        timestampMs: timestampMs,
      ),
    );
  }

  /// Encodes a courier envelope frame (`[16B msgId | 8B recipientId | 1B copies | sealedNoiseX]`).
  static Uint8List encodeCourierPayload({
    required Uint8List messageId16,
    required Uint8List recipientId8,
    required int copies,
    required Uint8List sealedNoiseX,
  }) {
    if (messageId16.length != 16 || recipientId8.length != 8) {
      throw ArgumentError('Invalid courier header field length');
    }
    final out = Uint8List(16 + 8 + 1 + sealedNoiseX.length)
      ..setRange(0, 16, messageId16)
      ..setRange(16, 24, recipientId8)
      ..[24] = copies.clamp(1, 16)
      ..setRange(25, 25 + sealedNoiseX.length, sealedNoiseX);
    return out;
  }

  static ({
    Uint8List messageId16,
    Uint8List recipientId8,
    int copies,
    Uint8List sealedNoiseX,
  })? decodeCourierPayload(Uint8List raw) {
    if (raw.length < 25 + 96) return null;
    return (
      messageId16: Uint8List.fromList(Uint8List.sublistView(raw, 0, 16)),
      recipientId8: Uint8List.fromList(Uint8List.sublistView(raw, 16, 24)),
      copies: raw[24],
      sealedNoiseX: Uint8List.fromList(Uint8List.sublistView(raw, 25)),
    );
  }

  static Uint8List encodeChannelPayload({
    required String channel,
    required String nickname,
    required String text,
  }) {
    final map = <String, String>{
      'c': channel,
      'n': nickname,
      't': text,
    };
    return Uint8List.fromList(utf8.encode(jsonEncode(map)));
  }

  static ({String channel, String nickname, String text})? decodeChannelPayload(
    Uint8List raw,
  ) {
    try {
      final decoded = jsonDecode(utf8.decode(raw)) as Map<String, dynamic>;
      final channel = decoded['c'] as String?;
      final text = decoded['t'] as String?;
      if (channel == null || text == null) return null;
      return (
        channel: channel,
        nickname: decoded['n'] as String? ?? 'anon',
        text: text,
      );
    } catch (_) {
      return null;
    }
  }

  void _evictExpired() {
    final cutoff = DateTime.now().subtract(entryTtl).millisecondsSinceEpoch;
    _outbox.removeWhere((_, entry) => entry.createdAtMs < cutoff);
    _transit.removeWhere((_, entry) => entry.createdAtMs < cutoff);
  }

  void clear() {
    for (final e in _outbox.values) {
      e.sealedEnvelope.fillRange(0, e.sealedEnvelope.length, 0);
    }
    for (final e in _transit.values) {
      e.sealedEnvelope.fillRange(0, e.sealedEnvelope.length, 0);
    }
    _outbox.clear();
    _transit.clear();
    _gossip.clear();
    _gossipDigests.clear();
  }
}
