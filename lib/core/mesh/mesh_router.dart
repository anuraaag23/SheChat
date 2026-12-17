import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:convert/convert.dart';
import 'package:crypto/crypto.dart' show sha256;

import '../crypto/identity_keys.dart';
import '../crypto/noise_protocol.dart';
import '../nostr/blossom_client.dart';
import '../nostr/nostr_client.dart';
import '../protocol/packet_codec.dart';
import 'courier_store.dart';
import 'mesh_transport.dart';

export 'courier_store.dart' show CourierStore, MeshPeer;

enum DeliveryRoute {
  bleMesh,
  noiseDirect,
  courierStoreAndForward,
  nostrRelay,
  localSystem,
}

enum ChatMediaKind {
  text,
  voice,
  image,
  file;

  static ChatMediaKind fromMime(String? mimeType, {String? fileName}) {
    final lower = (mimeType ?? '').toLowerCase();
    if (lower.startsWith('audio/')) return ChatMediaKind.voice;
    if (lower.startsWith('image/')) return ChatMediaKind.image;
    final ext = (fileName ?? '').split('.').last.toLowerCase();
    if (const <String>{'jpg', 'jpeg', 'png', 'webp', 'gif', 'bmp', 'heic'}
        .contains(ext)) {
      return ChatMediaKind.image;
    }
    if (const <String>{'m4a', 'mp3', 'aac', 'wav', 'ogg'}.contains(ext)) {
      return ChatMediaKind.voice;
    }
    if (lower.isNotEmpty || (fileName != null && fileName.isNotEmpty)) {
      return ChatMediaKind.file;
    }
    return ChatMediaKind.text;
  }
}

class ChatMessage {
  const ChatMessage({
    required this.id,
    required this.roomId,
    required this.senderIdHex,
    required this.senderNickname,
    required this.text,
    required this.timestampMs,
    required this.route,
    required this.isOutgoing,
    this.isSystem = false,
    this.isEncrypted = false,
    this.isDelivered = false,
    this.mediaKind = ChatMediaKind.text,
    this.attachmentPath,
    this.fileName,
    this.mimeType,
    this.attachmentBytes,
  });

  final String id;
  final String roomId; // e.g. '#mesh', '#geo-tdr1y', 'dm:<peerIdHex>'
  final String senderIdHex;
  final String senderNickname;
  final String text;
  final int timestampMs;
  final DeliveryRoute route;
  final bool isOutgoing;
  final bool isSystem;
  final bool isEncrypted;
  final bool isDelivered;
  final ChatMediaKind mediaKind;
  final String? attachmentPath;
  final String? fileName;
  final String? mimeType;
  final int? attachmentBytes;

  bool get hasAttachment => attachmentPath != null && attachmentPath!.isNotEmpty;

  ChatMessage copyWith({bool? isDelivered}) {
    return ChatMessage(
      id: id,
      roomId: roomId,
      senderIdHex: senderIdHex,
      senderNickname: senderNickname,
      text: text,
      timestampMs: timestampMs,
      route: route,
      isOutgoing: isOutgoing,
      isSystem: isSystem,
      isEncrypted: isEncrypted,
      isDelivered: isDelivered ?? this.isDelivered,
      mediaKind: mediaKind,
      attachmentPath: attachmentPath,
      fileName: fileName,
      mimeType: mimeType,
      attachmentBytes: attachmentBytes,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'roomId': roomId,
        'senderIdHex': senderIdHex,
        'senderNickname': senderNickname,
        'text': text,
        'timestampMs': timestampMs,
        'route': route.name,
        'isOutgoing': isOutgoing,
        'isSystem': isSystem,
        'isEncrypted': isEncrypted,
        'isDelivered': isDelivered,
        if (mediaKind != ChatMediaKind.text) 'mediaKind': mediaKind.name,
        if (attachmentPath != null) 'attachmentPath': attachmentPath,
        if (fileName != null) 'fileName': fileName,
        if (mimeType != null) 'mimeType': mimeType,
        if (attachmentBytes != null) 'attachmentBytes': attachmentBytes,
      };

  static ChatMessage? tryFromJson(Map<String, dynamic> json) {
    try {
      final routeName = json['route'] as String? ?? 'bleMesh';
      final route = DeliveryRoute.values.firstWhere(
        (r) => r.name == routeName,
        orElse: () => DeliveryRoute.bleMesh,
      );
      final mediaName = json['mediaKind'] as String? ?? 'text';
      final mediaKind = ChatMediaKind.values.firstWhere(
        (k) => k.name == mediaName,
        orElse: () => ChatMediaKind.text,
      );
      return ChatMessage(
        id: json['id'] as String,
        roomId: json['roomId'] as String,
        senderIdHex: json['senderIdHex'] as String,
        senderNickname: json['senderNickname'] as String,
        text: json['text'] as String,
        timestampMs: (json['timestampMs'] as num).toInt(),
        route: route,
        isOutgoing: json['isOutgoing'] as bool? ?? false,
        isSystem: json['isSystem'] as bool? ?? false,
        isEncrypted: json['isEncrypted'] as bool? ?? false,
        isDelivered: json['isDelivered'] as bool? ?? false,
        mediaKind: mediaKind,
        attachmentPath: json['attachmentPath'] as String?,
        fileName: json['fileName'] as String?,
        mimeType: json['mimeType'] as String?,
        attachmentBytes: (json['attachmentBytes'] as num?)?.toInt(),
      );
    } catch (_) {
      return null;
    }
  }
}

class _PendingPacket {
  _PendingPacket({
    required this.packet,
    required this.fromAddress,
    required this.receivedAt,
  });

  final MeshPacket packet;
  final String fromAddress;
  final DateTime receivedAt;
}

class _NoiseHandshakeSlot {
  _NoiseHandshakeSlot({
    required this.handshake,
    required this.createdAt,
  });

  final NoiseXXHandshake handshake;
  final DateTime createdAt;
}

/// Dual-transport SheChat mesh router coordinating local BLE mesh routing
/// (BFS source routing, FragmentManager, Noise_XX sessions, Noise_X couriers,
/// PBKDF2/AES-GCM channels, cover traffic) and Nostr/Tor global relays.
class MeshRouter {
  MeshRouter({
    required this._identity,
    required this.nickname,
    required this._bleTransport,
    this._nostrPool,
    BlossomClient? blossomClient,
    CourierStore? courierStore,
    String? attachmentsDirPath,
    this.enableRelayJitter = true,
  }) : _blossomClient = blossomClient ?? BlossomClient(),
       _courierStore = courierStore ?? CourierStore(),
       attachmentsDirPath =
           attachmentsDirPath ?? '${Directory.systemTemp.path}/shechat_media';

  static const int defaultTtl = 7;
  static const int denseGraphMaxTtl = 5;
  static const int denseGraphLinkThreshold = 6;
  static const int maxDedupEntries = 1000;
  static const Duration dedupExpiry = Duration(minutes: 5);
  static const Duration peerStaleTimeout = Duration(seconds: 180);

  PeerIdentity _identity;
  String nickname;
  final MeshTransport _bleTransport;
  final NostrRelayPool? _nostrPool;
  final BlossomClient _blossomClient;
  final CourierStore _courierStore;
  final String attachmentsDirPath;
  final bool enableRelayJitter;

  final Random _rng = Random.secure();
  final LinkedHashMap<String, DateTime> _seenPackets =
      LinkedHashMap<String, DateTime>();
  final Map<String, MeshPeer> _peersById = <String, MeshPeer>{};
  final Map<String, String> _peerIdByAddress = <String, String>{};
  final Map<String, String> _peerIdByNostrPub = <String, String>{};
  final Map<String, int> _rssiByAddress = <String, int>{};
  final Map<String, DateTime> _lastAnnounceReplyAt = <String, DateTime>{};
  final Set<String> _blockedPeerIds = <String>{};
  final Map<String, Uint8List> _pendingVerifyNonces = <String, Uint8List>{};

  final FragmentManager _fragmentManager = FragmentManager();
  final NoiseChannelEncryption _channelEncryption = NoiseChannelEncryption();
  final Map<String, NoiseSession> _noiseSessions = <String, NoiseSession>{};
  final Map<String, _NoiseHandshakeSlot> _handshakes =
      <String, _NoiseHandshakeSlot>{};
  final Map<String, List<({String id, String text})>> _pendingDirectMessages =
      <String, List<({String id, String text})>>{};
  final Map<String, List<MeshPacket>> _pendingEncryptedBeforeSession =
      <String, List<MeshPacket>>{};
  final Map<String, List<_PendingPacket>> _pendingVerification =
      <String, List<_PendingPacket>>{};

  final StreamController<ChatMessage> _messageController =
      StreamController<ChatMessage>.broadcast();
  final StreamController<List<MeshPeer>> _peersController =
      StreamController<List<MeshPeer>>.broadcast();
  final StreamController<BleAdapterState> _adapterController =
      StreamController<BleAdapterState>.broadcast();
  final StreamController<String> _deliveryAckController =
      StreamController<String>.broadcast();
  final StreamController<String> _securityNoticeController =
      StreamController<String>.broadcast();

  StreamSubscription<MeshTransportEvent>? _bleSub;
  StreamSubscription<NostrIncomingMessage>? _nostrSub;
  Timer? _announceTimer;
  Timer? _coverTrafficTimer;
  bool _started = false;
  bool _disposed = false;

  bool relayEnabled = true;
  bool sendDeliveryReceipts = true;
  bool coverTrafficEnabled = true;
  bool blossomEnabled = true;
  String blossomServerUrl = BlossomClient.defaultServerUrl;

  PeerIdentity get identity => _identity;
  Set<String> get lockedChannelNames => _channelEncryption.lockedChannelNames;
  Set<String> get blockedPeerIds => Set<String>.unmodifiable(_blockedPeerIds);
  CourierStore get courierStore => _courierStore;
  List<MeshPeer> get peers => _peersById.values.toList(growable: false);
  Set<String> get connectedBleAddresses => _bleTransport.connectedAddresses;
  BleAdapterState get bleAdapterState => _bleTransport.currentAdapterState;

  Stream<ChatMessage> get messages => _messageController.stream;
  Stream<List<MeshPeer>> get peerUpdates => _peersController.stream;
  Stream<BleAdapterState> get adapterUpdates => _adapterController.stream;
  Stream<String> get deliveryAcks => _deliveryAckController.stream;
  Stream<String> get securityNotices => _securityNoticeController.stream;

  Future<void> start({bool connectNostr = true}) async {
    if (_disposed || _started) return;
    _started = true;

    await _bleTransport.configureBle(peerIdHex: _identity.peerIdHex);
    _bleSub = _bleTransport.events.listen(_handleBleEvent);
    await _bleTransport.start();
    _adapterController.add(_bleTransport.currentAdapterState);

    if (_nostrPool != null) {
      _nostrSub = _nostrPool.messages.listen(
        (m) => unawaited(_handleNostrMessage(m)),
      );
      if (connectNostr) {
        unawaited(
          _nostrPool.connect(
            privateKeyHex: _identity.nostrPrivateKeyHex,
            publicKeyHex: _identity.nostrPublicKeyHex,
          ),
        );
      }
    }

    await broadcastAnnouncement();
    _announceTimer = Timer.periodic(
      const Duration(seconds: 25),
      (_) {
        _pruneStaleDirectPeers();
        unawaited(broadcastAnnouncement());
      },
    );
    _scheduleCoverTraffic();
  }

  void _scheduleCoverTraffic() {
    _coverTrafficTimer?.cancel();
    if (_disposed || !coverTrafficEnabled) return;
    final delaySec = 35 + _rng.nextInt(30); // 35..64s randomized cover interval
    _coverTrafficTimer = Timer(Duration(seconds: delaySec), () async {
      if (_disposed) return;
      if (coverTrafficEnabled &&
          _bleTransport.connectedAddresses.isNotEmpty &&
          _bleTransport.currentAdapterState == BleAdapterState.poweredOn) {
        // Low-overhead 1-hop padded cover frame matching privacy traffic analysis mitigation.
        final dummyRecipient = Uint8List.fromList(
          List<int>.generate(8, (_) => _rng.nextInt(256)),
        );
        final noise = Uint8List.fromList(
          List<int>.generate(48 + _rng.nextInt(48), (_) => _rng.nextInt(256)),
        );
        final cover = await _identity.signPacket(
          MeshPacket(
            type: PacketType.presencePing,
            ttl: 1,
            timestampMs: DateTime.now().millisecondsSinceEpoch,
            senderId: _identity.peerId,
            recipientId: dummyRecipient,
            payload: noise,
            isPadded: true,
          ),
        );
        _markSeen(cover);
        await _bleTransport.broadcast(cover.encode(padding: true));
      }
      _scheduleCoverTraffic();
    });
  }

  void _pruneStaleDirectPeers() {
    final now = DateTime.now();
    var changed = false;
    for (final p in _peersById.values) {
      if (p.isDirectBle &&
          now.difference(p.lastSeen) > peerStaleTimeout &&
          !_bleTransport.connectedAddresses.contains(p.bleAddress)) {
        p.isDirectBle = false;
        changed = true;
      }
    }
    _fragmentManager.pruneExpired(now: now);
    if (changed) _emitPeers();
  }

  /// Replaces identity & wipes active Noise sessions / queues (used for Stealth/Panic Wipe).
  Future<void> resetIdentity(
    PeerIdentity newIdentity, {
    required String newNickname,
    bool reconnectNostr = false,
  }) async {
    for (final s in _noiseSessions.values) {
      s.dispose();
    }
    _noiseSessions.clear();
    for (final h in _handshakes.values) {
      h.handshake.dispose();
    }
    _handshakes.clear();
    _pendingDirectMessages.clear();
    _pendingEncryptedBeforeSession.clear();
    _pendingVerification.clear();
    _pendingVerifyNonces.clear();
    _fragmentManager.clear();
    _peersById.clear();
    _peerIdByAddress.clear();
    _peerIdByNostrPub.clear();
    _rssiByAddress.clear();
    _lastAnnounceReplyAt.clear();
    _seenPackets.clear();
    _blockedPeerIds.clear();
    _channelEncryption.clear();
    _courierStore.clear();

    _identity = newIdentity;
    nickname = newNickname;
    await _bleTransport.configureBle(peerIdHex: _identity.peerIdHex);
    _emitPeers();

    if (_nostrPool != null) {
      _nostrPool.clearGeohashSubscriptions();
      if (reconnectNostr) {
        unawaited(
          _nostrPool.connect(
            privateKeyHex: _identity.nostrPrivateKeyHex,
            publicKeyHex: _identity.nostrPublicKeyHex,
          ),
        );
      } else {
        await _nostrPool.disconnect();
      }
    }
    if (_started) {
      await broadcastAnnouncement();
    }
  }

  void seedKnownPeers(Iterable<MeshPeer> savedPeers) {
    for (final peer in savedPeers) {
      _peersById[peer.peerIdHex] = peer;
      if (peer.nostrPublicKeyHex.isNotEmpty) {
        _peerIdByNostrPub[peer.nostrPublicKeyHex] = peer.peerIdHex;
      }
      if (peer.isBlocked) {
        _blockedPeerIds.add(peer.peerIdHex);
      }
    }
    _emitPeers();
  }

  Future<void> broadcastAnnouncement() async {
    if (_disposed) return;
    final directNeighborBytes = _peersById.values
        .where((p) => p.isDirectBle && !p.isBlocked)
        .take(10)
        .map((p) => _hexToBytes(p.peerIdHex))
        .toList(growable: false);

    final ann = PeerAnnouncement(
      nickname: nickname,
      ed25519PublicKey: Uint8List.fromList(_identity.ed25519PublicKey.bytes),
      x25519PublicKey: Uint8List.fromList(_identity.x25519PublicKey.bytes),
      nostrPublicKeyHex: _identity.nostrPublicKeyHex,
      oneTimePrekey: Uint8List.fromList(_identity.oneTimePrekeyPublic.bytes),
      directNeighbors: directNeighborBytes,
    );
    await _prepareAndSendPacket(
      MeshPacket(
        type: PacketType.announce,
        ttl: defaultTtl,
        timestampMs: DateTime.now().millisecondsSinceEpoch,
        senderId: _identity.peerId,
        payload: ann.encode(),
      ),
    );
  }

  Future<void> setChannelPassword(String roomId, String password) async {
    await _channelEncryption.setChannelPassword(password, roomId);
  }

  /// Sends a public or PBKDF2/AES-GCM encrypted message to `#channel` or `#geo-<hash>`.
  Future<ChatMessage> sendChannelMessage({
    required String roomId,
    required String text,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (roomId.startsWith('#geo-') && _nostrPool != null) {
      final geohash = roomId.substring(5);
      await _nostrPool.publishGeohashMessage(
        geohash: geohash,
        text: text,
        nickname: nickname,
      );
      final msg = ChatMessage(
        id: 'geo-$now-${_rng.nextInt(1 << 20)}',
        roomId: roomId,
        senderIdHex: _identity.peerIdHex,
        senderNickname: nickname,
        text: text,
        timestampMs: now,
        route: DeliveryRoute.nostrRelay,
        isOutgoing: true,
      );
      _emitMessage(msg);
      return msg;
    }

    final normalizedRoom = NoiseChannelEncryption.normalizeChannel(roomId);
    final isLocked = _channelEncryption.hasChannelKey(normalizedRoom);
    late final Uint8List payload;
    if (isLocked) {
      final cipherBytes = await _channelEncryption.encryptChannelMessage(
        text,
        normalizedRoom,
      );
      payload = Uint8List.fromList(
        utf8.encode(
          jsonEncode(<String, dynamic>{
            'c': normalizedRoom,
            'enc': 'gcm1',
            'ct': base64Encode(cipherBytes),
          }),
        ),
      );
    } else if (normalizedRoom == '#mesh') {
      // Wire format for public `#mesh` broadcast is plain UTF-8 text.
      payload = Uint8List.fromList(utf8.encode(text));
    } else {
      payload = CourierStore.encodeChannelPayload(
        channel: normalizedRoom,
        nickname: nickname,
        text: text,
      );
    }
    final packet = await _prepareAndSendPacket(
      MeshPacket(
        type: PacketType.publicChannel,
        ttl: defaultTtl,
        timestampMs: now,
        senderId: _identity.peerId,
        recipientId: kBroadcastRecipientBytes,
        payload: payload,
      ),
      recordPublicGossip: true,
    );

    final msg = ChatMessage(
      id: _packetDigestHex(packet),
      roomId: roomId,
      senderIdHex: _identity.peerIdHex,
      senderNickname: nickname,
      text: text,
      timestampMs: now,
      route: DeliveryRoute.bleMesh,
      isOutgoing: true,
      isEncrypted: isLocked,
    );
    _emitMessage(msg);
    return msg;
  }

  /// Sends an encrypted voice note, image, or file over BLE mesh / Noise.
  Future<ChatMessage> sendFileOrVoiceMessage({
    required String roomId,
    required String fileName,
    required String mimeType,
    required Uint8List bytes,
    String? localPreviewPath,
    String? captionText,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final safeName = MeshFilePacket.sanitizeFileName(fileName);
    final filePkt = MeshFilePacket(
      fileName: safeName,
      mimeType: mimeType,
      content: bytes,
      fileSize: bytes.length,
    );
    final encodedFile = filePkt.encode();
    if (encodedFile == null) {
      throw const PacketFormatException('File exceeds max 10MB protocol limit');
    }

    final savedPath = (localPreviewPath != null &&
            localPreviewPath.startsWith(attachmentsDirPath) &&
            File(localPreviewPath).existsSync())
        ? localPreviewPath
        : await _persistLocalFile(safeName, bytes);
    final mediaKind = ChatMediaKind.fromMime(mimeType, fileName: safeName);
    final displayLabel = captionText ??
        switch (mediaKind) {
          ChatMediaKind.voice => 'Voice note ($safeName)',
          ChatMediaKind.image => 'Image: $safeName',
          _ => 'File: $safeName (${(bytes.length / 1024).toStringAsFixed(1)} KB)',
        };

    final msgIdHex = hex.encode(
      List<int>.generate(16, (_) => _rng.nextInt(256)),
    );

    if (roomId.startsWith('dm:')) {
      final peerIdHex = roomId.substring(3);
      final peer = _peersById[peerIdHex];
      if (peer == null) throw StateError('Unknown peer: $peerIdHex');
      final session = _noiseSessions[peerIdHex];
      final recentlySeenOnMesh = peer.isDirectBle ||
          (DateTime.now().difference(peer.lastSeen) <=
                  const Duration(seconds: 90) &&
              _bleTransport.connectedAddresses.isNotEmpty);

      if (!recentlySeenOnMesh &&
          !peer.isDirectBle &&
          _nostrPool != null &&
          _nostrPool.connectedRelayCount > 0 &&
          peer.nostrPublicKeyHex.isNotEmpty) {
        if (bytes.length > NostrRelayPool.kMaxNostrMediaBytes) {
          if (!blossomEnabled) {
            throw const PacketFormatException(
              'Media exceeds 256 KB Nostr relay cap (enable Blossom for up to 10 MB)',
            );
          }
          final descriptor = await _blossomClient.uploadEncryptedBlob(
            serverUrl: blossomServerUrl,
            nostrPrivateKeyHex: _identity.nostrPrivateKeyHex,
            plaintextBytes: bytes,
            fileName: safeName,
            mimeType: mimeType,
            routedOverTor: _nostrPool.isTorProxyActive,
          );
          final ok = await _nostrPool.publishPrivateDm(
            recipientPublicKeyHex: peer.nostrPublicKeyHex,
            text: descriptor.encodeWire(),
            nickname: nickname,
            recipientPeerIdHex: peer.peerIdHex,
            senderPeerIdHex: _identity.peerIdHex,
            messageId: msgIdHex,
          );
          if (!ok) {
            throw const PacketFormatException('Blossom DM publish failed');
          }
          final msg = ChatMessage(
            id: msgIdHex,
            roomId: roomId,
            senderIdHex: _identity.peerIdHex,
            senderNickname: nickname,
            text: displayLabel,
            timestampMs: now,
            route: DeliveryRoute.nostrRelay,
            isOutgoing: true,
            isEncrypted: true,
            mediaKind: mediaKind,
            attachmentPath: savedPath,
            fileName: safeName,
            mimeType: mimeType,
            attachmentBytes: bytes.length,
          );
          _emitMessage(msg);
          return msg;
        }
        final ok = await _nostrPool.publishPrivateFile(
          recipientPublicKeyHex: peer.nostrPublicKeyHex,
          filePacketBytes: encodedFile,
          nickname: nickname,
          recipientPeerIdHex: peer.peerIdHex,
          senderPeerIdHex: _identity.peerIdHex,
        );
        if (!ok) {
          throw const PacketFormatException('Nostr media publish failed');
        }
        final msg = ChatMessage(
          id: msgIdHex,
          roomId: roomId,
          senderIdHex: _identity.peerIdHex,
          senderNickname: nickname,
          text: displayLabel,
          timestampMs: now,
          route: DeliveryRoute.nostrRelay,
          isOutgoing: true,
          isEncrypted: true,
          mediaKind: mediaKind,
          attachmentPath: savedPath,
          fileName: safeName,
          mimeType: mimeType,
          attachmentBytes: bytes.length,
        );
        _emitMessage(msg);
        return msg;
      }

      if (session != null && recentlySeenOnMesh) {
        final noisePayload = NoisePayload(
          type: NoisePayloadType.fileTransfer,
          data: encodedFile,
        ).encode();
        final ciphertext = await session.encrypt(noisePayload);
        await _prepareAndSendPacket(
          MeshPacket(
            version: kMeshProtocolVersionV2,
            type: PacketType.noiseEncrypted,
            ttl: defaultTtl,
            timestampMs: now,
            senderId: _identity.peerId,
            recipientId: _hexToBytes(peerIdHex),
            payload: ciphertext,
            isPadded: true,
          ),
          targetPeer: peer,
        );
      } else {
        await initiateNoiseHandshake(peerIdHex);
        // Send signed directed FILE_TRANSFER packet as fallback while handshake starts.
        await _prepareAndSendPacket(
          MeshPacket(
            version: kMeshProtocolVersionV2,
            type: PacketType.fileTransfer,
            ttl: defaultTtl,
            timestampMs: now,
            senderId: _identity.peerId,
            recipientId: _hexToBytes(peerIdHex),
            payload: encodedFile,
          ),
          targetPeer: peer,
        );
      }
      final msg = ChatMessage(
        id: msgIdHex,
        roomId: roomId,
        senderIdHex: _identity.peerIdHex,
        senderNickname: nickname,
        text: displayLabel,
        timestampMs: now,
        route: DeliveryRoute.noiseDirect,
        isOutgoing: true,
        isEncrypted: session != null,
        mediaKind: mediaKind,
        attachmentPath: savedPath,
        fileName: safeName,
        mimeType: mimeType,
        attachmentBytes: bytes.length,
      );
      _emitMessage(msg);
      return msg;
    }

    if (roomId.startsWith('#geo-') && _nostrPool != null) {
      if (_nostrPool.connectedRelayCount <= 0) {
        throw const PacketFormatException(
          'No Nostr relays connected for Geohash media send',
        );
      }
      final geohash = roomId.substring(5);
      if (bytes.length > NostrRelayPool.kMaxNostrMediaBytes) {
        if (!blossomEnabled) {
          throw const PacketFormatException(
            'Media exceeds 256 KB Nostr relay cap (enable Blossom for up to 10 MB)',
          );
        }
        final descriptor = await _blossomClient.uploadEncryptedBlob(
          serverUrl: blossomServerUrl,
          nostrPrivateKeyHex: _identity.nostrPrivateKeyHex,
          plaintextBytes: bytes,
          fileName: safeName,
          mimeType: mimeType,
          routedOverTor: _nostrPool.isTorProxyActive,
        );
        final ok = await _nostrPool.publishGeohashMessage(
          geohash: geohash,
          text: descriptor.encodeWire(),
          nickname: nickname,
        );
        if (!ok) {
          throw const PacketFormatException('Blossom Geohash publish failed');
        }
        final msg = ChatMessage(
          id: msgIdHex,
          roomId: roomId,
          senderIdHex: _identity.peerIdHex,
          senderNickname: nickname,
          text: displayLabel,
          timestampMs: now,
          route: DeliveryRoute.nostrRelay,
          isOutgoing: true,
          isEncrypted: true,
          mediaKind: mediaKind,
          attachmentPath: savedPath,
          fileName: safeName,
          mimeType: mimeType,
          attachmentBytes: bytes.length,
        );
        _emitMessage(msg);
        return msg;
      }
      final ok = await _nostrPool.publishGeohashMedia(
        geohash: geohash,
        filePacketBytes: encodedFile,
        senderPeerIdHex: _identity.peerIdHex,
        nickname: nickname,
      );
      if (!ok) {
        throw const PacketFormatException('Geohash media publish failed');
      }
      final msg = ChatMessage(
        id: msgIdHex,
        roomId: roomId,
        senderIdHex: _identity.peerIdHex,
        senderNickname: nickname,
        text: displayLabel,
        timestampMs: now,
        route: DeliveryRoute.nostrRelay,
        isOutgoing: true,
        mediaKind: mediaKind,
        attachmentPath: savedPath,
        fileName: safeName,
        mimeType: mimeType,
        attachmentBytes: bytes.length,
      );
      _emitMessage(msg);
      return msg;
    }

    await _prepareAndSendPacket(
      MeshPacket(
        version: kMeshProtocolVersionV2,
        type: PacketType.fileTransfer,
        ttl: defaultTtl,
        timestampMs: now,
        senderId: _identity.peerId,
        recipientId: kBroadcastRecipientBytes,
        payload: encodedFile,
      ),
      recordPublicGossip: true,
    );
    final msg = ChatMessage(
      id: msgIdHex,
      roomId: roomId,
      senderIdHex: _identity.peerIdHex,
      senderNickname: nickname,
      text: displayLabel,
      timestampMs: now,
      route: DeliveryRoute.bleMesh,
      isOutgoing: true,
      mediaKind: mediaKind,
      attachmentPath: savedPath,
      fileName: safeName,
      mimeType: mimeType,
      attachmentBytes: bytes.length,
    );
    _emitMessage(msg);
    return msg;
  }

  /// Sends an end-to-end encrypted direct message to [peerIdHex] using
  /// `Noise_XX` + `NoisePayload` TLVs, falling back to Nostr NIP-17 wire DMs
  /// or `Noise_X` store-and-forward couriers when offline/out of mesh range.
  Future<ChatMessage> sendDirectMessage({
    required String peerIdHex,
    required String text,
  }) async {
    final peer = _peersById[peerIdHex];
    if (peer == null) {
      throw StateError('Unknown peer: $peerIdHex');
    }
    if (peer.isBlocked) {
      throw StateError('Cannot message blocked peer: $peerIdHex');
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final msgId16 = Uint8List.fromList(
      List<int>.generate(16, (_) => _rng.nextInt(256)),
    );
    final msgIdHex = hex.encode(msgId16);

    DeliveryRoute route;
    var session = _noiseSessions[peerIdHex];
    if (session != null && session.needsRekey) {
      _noiseSessions.remove(peerIdHex)?.dispose();
      peer.noiseReady = false;
      session = null;
    }

    final recentlySeenOnMesh = peer.isDirectBle ||
        (DateTime.now().difference(peer.lastSeen) <= const Duration(seconds: 90) &&
            _bleTransport.connectedAddresses.isNotEmpty);

    if (session != null && recentlySeenOnMesh) {
      await _sendEncryptedDmText(
        recipientPeer: peer,
        session: session,
        messageId: msgIdHex,
        text: text,
        timestampMs: now,
      );
      route = DeliveryRoute.noiseDirect;
    } else if (_nostrPool != null &&
        _nostrPool.connectedRelayCount > 0 &&
        peer.nostrPublicKeyHex.isNotEmpty &&
        !peer.isDirectBle) {
      await _nostrPool.publishPrivateDm(
        recipientPublicKeyHex: peer.nostrPublicKeyHex,
        text: text,
        nickname: nickname,
        recipientPeerIdHex: peer.peerIdHex,
        senderPeerIdHex: _identity.peerIdHex,
        messageId: msgIdHex,
      );
      route = DeliveryRoute.nostrRelay;
    } else if (recentlySeenOnMesh) {
      _pendingDirectMessages
          .putIfAbsent(peerIdHex, () => <({String id, String text})>[])
          .add((id: msgIdHex, text: text));
      await initiateNoiseHandshake(peerIdHex);
      route = DeliveryRoute.noiseDirect;
    } else {
      final dmBody = jsonEncode(<String, dynamic>{
        'id': msgIdHex,
        't': text,
        'n': nickname,
        'ts': now,
      });
      await _enqueueCourierEnvelope(
        recipientPeer: peer,
        dmBodyJson: dmBody,
        timestampMs: now,
        msgId16: msgId16,
      );
      route = DeliveryRoute.courierStoreAndForward;
    }

    final msg = ChatMessage(
      id: msgIdHex,
      roomId: 'dm:$peerIdHex',
      senderIdHex: _identity.peerIdHex,
      senderNickname: nickname,
      text: text,
      timestampMs: now,
      route: route,
      isOutgoing: true,
      isEncrypted: true,
    );
    _emitMessage(msg);
    return msg;
  }

  Future<void> initiateNoiseHandshake(String peerIdHex) async {
    if (_noiseSessions.containsKey(peerIdHex) ||
        _handshakes.containsKey(peerIdHex)) {
      return;
    }
    final peer = _peersById[peerIdHex];
    if (peer == null || peer.isBlocked) return;

    // Empty prologue preserves wire compatibility with standard Noise sessions.
    final handshake = await NoiseXXHandshake.create(
      isInitiator: true,
      localStaticKeyPair: _identity.x25519KeyPair,
      prologue: Uint8List(0),
    );
    _handshakes[peerIdHex] = _NoiseHandshakeSlot(
      handshake: handshake,
      createdAt: DateTime.now(),
    );

    final (msg1, _) = await handshake.writeMessage();
    await _prepareAndSendPacket(
      MeshPacket(
        type: PacketType.noiseHandshake,
        ttl: defaultTtl,
        timestampMs: DateTime.now().millisecondsSinceEpoch,
        senderId: _identity.peerId,
        recipientId: _hexToBytes(peerIdHex),
        payload: msg1,
        isPadded: true,
      ),
      targetPeer: peer,
    );
  }

  Future<void> _sendEncryptedDmText({
    required MeshPeer recipientPeer,
    required NoiseSession session,
    required String messageId,
    required String text,
    required int timestampMs,
  }) async {
    final chunks = PrivateMessagePacket.chunkTextForWire(text);
    for (var i = 0; i < chunks.length; i++) {
      final chunkId = i == 0 ? messageId : '$messageId#$i';
      final tlv = PrivateMessagePacket(
        messageId: chunkId,
        content: chunks[i],
      ).encode();
      if (tlv == null) continue;
      final payload = NoisePayload(
        type: NoisePayloadType.privateMessage,
        data: tlv,
      );
      await _sendNoisePayload(
        recipientPeer: recipientPeer,
        session: session,
        noisePayload: payload,
        timestampMs: timestampMs,
      );
    }
  }

  Future<void> _sendNoisePayload({
    required MeshPeer recipientPeer,
    required NoiseSession session,
    required NoisePayload noisePayload,
    int? timestampMs,
  }) async {
    final encrypted = await session.encrypt(noisePayload.encode());
    await _prepareAndSendPacket(
      MeshPacket(
        type: PacketType.noiseEncrypted,
        ttl: defaultTtl,
        timestampMs: timestampMs ?? DateTime.now().millisecondsSinceEpoch,
        senderId: _identity.peerId,
        recipientId: _hexToBytes(recipientPeer.peerIdHex),
        payload: encrypted,
        isPadded: true,
      ),
      targetPeer: recipientPeer,
    );
  }

  Future<MeshPacket> _prepareAndSendPacket(
    MeshPacket draft, {
    MeshPeer? targetPeer,
    String? excludeAddress,
    bool recordPublicGossip = false,
  }) async {
    var routed = draft;
    if (draft.type != PacketType.fragment &&
        draft.recipientId != null &&
        !isBroadcastRecipient(draft.recipientId)) {
      final destHex = hex.encode(draft.recipientId!);
      final hops = _computeSourceRoute(destHex);
      if (hops != null && hops.isNotEmpty) {
        routed = draft.copyWith(
          version: kMeshProtocolVersionV2,
          sourceRoute: hops,
        );
      }
    }

    final signed = await _identity.signPacket(routed);
    _markSeen(signed);
    if (recordPublicGossip) {
      _courierStore.recordPublicGossip(
        signed.encode(padding: false),
        signed.timestampMs,
      );
    }

    final frames = FragmentManager.createFragments(signed);
    if (frames.isEmpty) {
      throw const PacketFormatException(
        'Packet exceeds maximum BLE fragmentation window',
      );
    }
    for (final frame in frames) {
      final encoded = frame.encode(padding: frame.type.shouldPadForBle);
      if (targetPeer != null) {
        await _sendPacketTowardPeer(targetPeer, encoded);
      } else {
        await _bleTransport.broadcast(encoded, excludeAddress: excludeAddress);
      }
    }
    return signed;
  }

  /// Official `RoutePlanner.shortestPath` BFS over confirmed BLE links & `GossipTLV` neighbors.
  List<Uint8List>? _computeSourceRoute(String dstPeerId) {
    final src = _identity.peerIdHex;
    if (src == dstPeerId) return null;

    final adj = <String, Set<String>>{};
    void addEdge(String a, String b) {
      if (a == b) return;
      adj.putIfAbsent(a, () => <String>{}).add(b);
      adj.putIfAbsent(b, () => <String>{}).add(a);
    }

    for (final peer in _peersById.values) {
      if (peer.isBlocked) continue;
      if (peer.isDirectBle) {
        addEdge(src, peer.peerIdHex);
      }
      for (final nb in peer.neighbors) {
        addEdge(peer.peerIdHex, nb);
      }
    }

    if (!adj.containsKey(src) || !adj.containsKey(dstPeerId)) return null;
    if (adj[src]!.contains(dstPeerId)) return null; // Direct neighbor doesn't need route.

    final prev = <String, String?>{src: null};
    final queue = Queue<String>()..add(src);
    var found = false;
    while (queue.isNotEmpty && !found) {
      final u = queue.removeFirst();
      for (final v in adj[u] ?? const <String>{}) {
        if (!prev.containsKey(v)) {
          prev[v] = u;
          if (v == dstPeerId) {
            found = true;
            break;
          }
          queue.add(v);
        }
      }
    }
    if (!found) return null;

    final path = <String>[];
    String? cur = dstPeerId;
    while (cur != null) {
      path.add(cur);
      cur = prev[cur];
    }
    final forward = path.reversed.toList(growable: false);
    if (forward.length < 3) return null;
    return forward
        .sublist(1, forward.length - 1)
        .map(_hexToBytes)
        .toList(growable: false);
  }

  Future<String> _persistLocalFile(String fileName, Uint8List bytes) async {
    final safeName = MeshFilePacket.sanitizeFileName(fileName);
    final dir = Directory(attachmentsDirPath);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    final targetPath = '${dir.path}${Platform.pathSeparator}${DateTime.now().millisecondsSinceEpoch}_$safeName';
    final file = File(targetPath);
    await file.writeAsBytes(bytes, flush: true);
    return file.path;
  }

  /// Toggles favorite status and sends `[FAVORITED]:npub` / `[UNFAVORITED]:npub` notification.
  Future<void> togglePeerFavorite(String peerIdHex) async {
    final peer = _peersById[peerIdHex];
    if (peer == null) return;
    peer.isFavorite = !peer.isFavorite;
    _emitPeers();

    final ctrlText = FavoriteControlMessage(
      isFavorite: peer.isFavorite,
      npub: _identity.npub,
    ).encode();

    final session = _noiseSessions[peerIdHex];
    if (session != null) {
      final msgId = hex.encode(
        List<int>.generate(16, (_) => _rng.nextInt(256)),
      );
      final tlv = PrivateMessagePacket(messageId: msgId, content: ctrlText).encode();
      if (tlv != null) {
        await _sendNoisePayload(
          recipientPeer: peer,
          session: session,
          noisePayload: NoisePayload(type: NoisePayloadType.privateMessage, data: tlv),
        );
      }
    } else if (_nostrPool != null &&
        _nostrPool.connectedRelayCount > 0 &&
        peer.nostrPublicKeyHex.isNotEmpty) {
      await _nostrPool.publishPrivateDm(
        recipientPublicKeyHex: peer.nostrPublicKeyHex,
        text: ctrlText,
        nickname: nickname,
        recipientPeerIdHex: peer.peerIdHex,
        senderPeerIdHex: _identity.peerIdHex,
        messageId: hex.encode(List<int>.generate(16, (_) => _rng.nextInt(256))),
      );
    }
  }

  void setPeerBlocked(String peerIdHex, bool blocked) {
    if (blocked) {
      _blockedPeerIds.add(peerIdHex);
    } else {
      _blockedPeerIds.remove(peerIdHex);
    }
    final peer = _peersById[peerIdHex];
    if (peer != null) {
      peer.isBlocked = blocked;
      _emitPeers();
    }
  }

  /// Verifies a scanned verification QR payload and triggers mutual
  /// Noise challenge if a live encrypted session exists.
  Future<MeshPeer?> verifyPeerFromQr(VerificationQrData qr) async {
    final xPub = Uint8List.fromList(hex.decode(qr.noiseKeyHex));
    final edPub = Uint8List.fromList(hex.decode(qr.signKeyHex));
    if (xPub.length != 32 || edPub.length != 32) return null;

    final derivedId = await PeerIdentity.derivePeerId(xPub);
    final peerIdHex = hex.encode(derivedId);
    final nostrHex = qr.npub != null ? (PeerIdentity.decodeNpubToHex(qr.npub!) ?? '') : '';

    final existing = _peersById[peerIdHex];
    final peer = existing ??
        MeshPeer(
          peerIdHex: peerIdHex,
          nickname: qr.nickname,
          ed25519PublicKey: edPub,
          x25519PublicKey: xPub,
          nostrPublicKeyHex: nostrHex,
        );
    peer.isVerified = true;
    if (nostrHex.isNotEmpty && peer.nostrPublicKeyHex.isEmpty) {
      peer.nostrPublicKeyHex = nostrHex;
      _peerIdByNostrPub[nostrHex] = peerIdHex;
    }
    _peersById[peerIdHex] = peer;
    _emitPeers();

    final session = _noiseSessions[peerIdHex];
    if (session != null) {
      final nonceA = Uint8List.fromList(
        List<int>.generate(16, (_) => _rng.nextInt(256)),
      );
      _pendingVerifyNonces[peerIdHex] = nonceA;
      final challengeBytes = VerificationQrData.buildVerifyChallenge(
        peer.x25519PublicKey.map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
        nonceA,
      );
      await _sendNoisePayload(
        recipientPeer: peer,
        session: session,
        noisePayload: NoisePayload(
          type: NoisePayloadType.verifyChallenge,
          data: challengeBytes,
        ),
      );
    }
    return peer;
  }

  Future<void> _enqueueCourierEnvelope({
    required MeshPeer recipientPeer,
    required String dmBodyJson,
    required int timestampMs,
    Uint8List? msgId16,
  }) async {
    final recipientKey = recipientPeer.oneTimePrekey ?? recipientPeer.x25519PublicKey;
    final sealed = await NoiseXSealedBox.seal(
      senderStaticKeyPair: _identity.x25519KeyPair,
      recipientPublicKey: recipientKey,
      plaintext: Uint8List.fromList(utf8.encode(dmBodyJson)),
      prologue: utf8.encode('shechat-courier-v2'),
    );
    final effectiveMsgId = msgId16 ??
        Uint8List.fromList(List<int>.generate(16, (_) => _rng.nextInt(256)));
    final envelopePayload = CourierStore.encodeCourierPayload(
      messageId16: effectiveMsgId,
      recipientId8: _hexToBytes(recipientPeer.peerIdHex),
      copies: 4,
      sealedNoiseX: sealed,
    );
    _courierStore.enqueueOutbox(
      messageIdHex: hex.encode(effectiveMsgId),
      recipientIdHex: recipientPeer.peerIdHex,
      sealedEnvelope: envelopePayload,
    );
    // If any neighbor is present, spray one copy right away.
    if (_bleTransport.connectedAddresses.isNotEmpty) {
      await _sprayCourierEntry(
        _courierStore.outboxEntries.last,
        targetAddress: _bleTransport.connectedAddresses.first,
      );
    }
  }

  Future<void> _sprayCourierEntry(
    CourierEntry entry, {
    required String targetAddress,
  }) async {
    final packet = await _identity.signPacket(
      MeshPacket(
        type: PacketType.courierEnvelope,
        ttl: 3,
        timestampMs: DateTime.now().millisecondsSinceEpoch,
        senderId: _identity.peerId,
        recipientId: _hexToBytes(entry.recipientIdHex),
        payload: entry.sealedEnvelope,
      ),
    );
    _markSeen(packet);
    await _bleTransport.sendToAddress(targetAddress, packet.encode());
  }

  Future<void> _sendPacketTowardPeer(MeshPeer peer, Uint8List bytes) async {
    if (peer.bleAddress != null &&
        _bleTransport.connectedAddresses.contains(peer.bleAddress)) {
      final ok = await _bleTransport.sendToAddress(peer.bleAddress!, bytes);
      if (ok) return;
    }
    await _bleTransport.broadcast(bytes);
  }

  void _handleBleEvent(MeshTransportEvent event) {
    if (_disposed) return;
    switch (event) {
      case MeshAdapterStateEvent(:final state):
        if (state != BleAdapterState.poweredOn) {
          _rssiByAddress.clear();
          if (_peersById.values.any((p) => p.isDirectBle)) {
            for (final peer in _peersById.values) {
              peer.isDirectBle = false;
            }
            _emitPeers();
          }
        } else {
          unawaited(broadcastAnnouncement());
        }
        _adapterController.add(state);
      case MeshPeerConnectedEvent(:final peerAddress, :final rssi):
        if (rssi != null) {
          _rssiByAddress[peerAddress] = rssi;
        }
        final knownPeerId = _peerIdByAddress[peerAddress];
        if (knownPeerId != null && _peersById.containsKey(knownPeerId)) {
          _peersById[knownPeerId]!
            ..isDirectBle = true
            ..rssi = rssi ?? _peersById[knownPeerId]!.rssi
            ..lastSeen = DateTime.now();
          _emitPeers();
        }
        unawaited(_onDirectPeerConnected(peerAddress));
      case MeshPeerDisconnectedEvent(:final peerAddress):
        _rssiByAddress.remove(peerAddress);
        final knownPeerId = _peerIdByAddress[peerAddress];
        if (knownPeerId != null && _peersById.containsKey(knownPeerId)) {
          _peersById[knownPeerId]!.isDirectBle = false;
          _emitPeers();
        }
      case MeshPacketReceivedEvent(:final fromAddress, :final data):
        unawaited(_handleIncomingBleBytes(fromAddress, data));
    }
  }

  Future<void> _onDirectPeerConnected(String peerAddress) async {
    await broadcastAnnouncement();
    // Gossip recent public history and spray pending couriers opportunistically.
    for (final gossip in _courierStore.gossipHistory.take(15)) {
      await _bleTransport.sendToAddress(peerAddress, gossip.packetBytes);
    }
    for (final entry in _courierStore.outboxEntries) {
      if (entry.remainingCopies > 0 &&
          !entry.deliveredToCouriers.contains(peerAddress)) {
        entry.deliveredToCouriers.add(peerAddress);
        entry.remainingCopies = max(0, entry.remainingCopies - 1);
        await _sprayCourierEntry(entry, targetAddress: peerAddress);
      }
    }
    for (final entry in _courierStore.transitEntries) {
      if (entry.remainingCopies > 0 &&
          !entry.deliveredToCouriers.contains(peerAddress)) {
        entry.deliveredToCouriers.add(peerAddress);
        entry.remainingCopies = max(0, entry.remainingCopies - 1);
        await _sprayCourierEntry(entry, targetAddress: peerAddress);
      }
    }
  }

  Future<void> _handleIncomingBleBytes(String fromAddress, Uint8List raw) async {
    MeshPacket packet;
    try {
      packet = MeshPacket.decode(raw);
    } on PacketFormatException {
      return; // Silently drop malformed or corrupted frames.
    }

    if (packet.type == PacketType.fragment) {
      if (_isDuplicate(packet)) return;
      _markSeen(packet);
      final senderIdHex = hex.encode(packet.senderId);
      if (senderIdHex == _identity.peerIdHex || _blockedPeerIds.contains(senderIdHex)) {
        return;
      }
      final reassembled = _fragmentManager.acceptFragment(packet);
      if (reassembled != null) {
        await _dispatchDecodedPacket(fromAddress, reassembled, reassembled.encode(padding: false));
      } else {
        await _maybeRelay(packet, excludeAddress: fromAddress);
      }
      return;
    }

    await _dispatchDecodedPacket(fromAddress, packet, raw);
  }

  Future<void> _dispatchDecodedPacket(
    String fromAddress,
    MeshPacket packet,
    Uint8List raw,
  ) async {
    if (_isDuplicate(packet)) return;
    _markSeen(packet);

    final senderIdHex = hex.encode(packet.senderId);
    if (senderIdHex == _identity.peerIdHex || _blockedPeerIds.contains(senderIdHex)) {
      return;
    }

    if (packet.type == PacketType.announce) {
      await _handleAnnounce(packet, fromAddress);
      return;
    }

    final senderPeer = _peersById[senderIdHex];
    if (senderPeer == null || packet.signature == null) {
      if (packet.signature != null) {
        final queue = _pendingVerification.putIfAbsent(
          senderIdHex,
          () => <_PendingPacket>[],
        );
        if (queue.length < 20) {
          queue.add(
            _PendingPacket(
              packet: packet,
              fromAddress: fromAddress,
              receivedAt: DateTime.now(),
            ),
          );
        }
      }
      return;
    }

    final verified = await PeerIdentity.verifyPacketSignature(
      packet,
      senderPeer.ed25519PublicKey,
    );
    if (!verified) {
      return; // Reject forged/tampered packet before processing or relaying!
    }

    await _processVerifiedPacket(packet, senderPeer, fromAddress, raw);
  }

  Future<void> _handleAnnounce(MeshPacket packet, String fromAddress) async {
    PeerAnnouncement ann;
    try {
      ann = PeerAnnouncement.decode(packet.payload);
    } on PacketFormatException {
      return;
    }

    // Bind senderId strictly to SHA256(x25519PublicKey)[0..8] to stop spoofing.
    final derivedSenderId = await PeerIdentity.derivePeerId(ann.x25519PublicKey);
    final derivedHex = hex.encode(derivedSenderId);
    final packetSenderHex = hex.encode(packet.senderId);
    if (derivedHex != packetSenderHex) return;

    final sigOk = await PeerIdentity.verifyPacketSignature(
      packet,
      ann.ed25519PublicKey,
    );
    if (!sigOk) return;

    final existing = _peersById[derivedHex];
    if (existing != null &&
        (!_bytesEqual(existing.x25519PublicKey, ann.x25519PublicKey) ||
            !_bytesEqual(existing.ed25519PublicKey, ann.ed25519PublicKey))) {
      // Key mismatch on existing verified peer identity -> reject spoofing attempt.
      return;
    }

    final isDirect = packet.ttl == defaultTtl || (existing?.isDirectBle ?? false);
    final nextAddress =
        packet.ttl == defaultTtl ? fromAddress : existing?.bleAddress;
    if (existing?.bleAddress != null &&
        nextAddress != null &&
        existing!.bleAddress != nextAddress) {
      _peerIdByAddress.remove(existing.bleAddress);
    }
    final resolvedNostrHex = ann.nostrPublicKeyHex.isNotEmpty
        ? ann.nostrPublicKeyHex
        : (existing?.nostrPublicKeyHex ?? '');
    final neighborHexes = ann.directNeighbors.map(hex.encode).toList(growable: false);

    final peer = MeshPeer(
      peerIdHex: derivedHex,
      nickname: ann.nickname,
      ed25519PublicKey: ann.ed25519PublicKey,
      x25519PublicKey: ann.x25519PublicKey,
      nostrPublicKeyHex: resolvedNostrHex,
      oneTimePrekey: ann.oneTimePrekey ?? existing?.oneTimePrekey,
      bleAddress: nextAddress,
      rssi: _rssiByAddress[fromAddress] ?? existing?.rssi,
      isDirectBle: isDirect,
      noiseReady: _noiseSessions.containsKey(derivedHex),
      isVerified: existing?.isVerified ?? false,
      isFavorite: existing?.isFavorite ?? false,
      theyFavoritedUs: existing?.theyFavoritedUs ?? false,
      isBlocked: existing?.isBlocked ?? _blockedPeerIds.contains(derivedHex),
      neighbors: neighborHexes,
      lastSeen: DateTime.now(),
    );
    _peersById[derivedHex] = peer;
    if (peer.bleAddress != null) {
      _peerIdByAddress[peer.bleAddress!] = derivedHex;
    }
    if (resolvedNostrHex.isNotEmpty) {
      _peerIdByNostrPub[resolvedNostrHex] = derivedHex;
    }
    _emitPeers();

    if (packet.ttl == defaultTtl && (existing == null || !existing.isDirectBle)) {
      final now = DateTime.now();
      final lastReply = _lastAnnounceReplyAt[derivedHex];
      if (lastReply == null || now.difference(lastReply) >= const Duration(seconds: 2)) {
        _lastAnnounceReplyAt[derivedHex] = now;
        unawaited(broadcastAnnouncement());
      }
    }

    // Deliver any transit couriers addressed to this newly seen peer!
    for (final transit in _courierStore.transitEntries) {
      if (transit.recipientIdHex == derivedHex) {
        await _sprayCourierEntry(transit, targetAddress: fromAddress);
      }
    }
    for (final outbox in _courierStore.outboxEntries) {
      if (outbox.recipientIdHex == derivedHex) {
        await _sprayCourierEntry(outbox, targetAddress: fromAddress);
      }
    }

    // Replay any queued packets awaiting this peer's announcement keys.
    final pending = _pendingVerification.remove(derivedHex);
    if (pending != null) {
      final now = DateTime.now();
      for (final item in pending) {
        if (now.difference(item.receivedAt) <= const Duration(seconds: 15)) {
          final ok = await PeerIdentity.verifyPacketSignature(
            item.packet,
            peer.ed25519PublicKey,
          );
          if (ok) {
            await _processVerifiedPacket(
              item.packet,
              peer,
              item.fromAddress,
              item.packet.encode(padding: false),
            );
          }
        }
      }
    }

    await _maybeRelay(packet, excludeAddress: fromAddress);
  }

  Future<void> _processVerifiedPacket(
    MeshPacket packet,
    MeshPeer senderPeer,
    String fromAddress,
    Uint8List rawBytes,
  ) async {
    if (senderPeer.isBlocked) return;
    senderPeer.lastSeen = DateTime.now();

    final isBroadcast =
        packet.recipientId == null || isBroadcastRecipient(packet.recipientId);
    final isForUs =
        packet.recipientId != null &&
        hex.encode(packet.recipientId!) == _identity.peerIdHex;

    switch (packet.type) {
      case PacketType.publicChannel:
        if (isBroadcast) {
          await _handlePublicChannelPacket(packet, senderPeer, rawBytes);
        } else if (isForUs) {
          await _handlePublicChannelPacket(packet, senderPeer, rawBytes);
        }
        await _maybeRelay(packet, excludeAddress: fromAddress);

      case PacketType.fileTransfer:
        if (isBroadcast || isForUs) {
          await _handleFileTransferPacket(
            packet,
            senderPeer,
            isPrivate: isForUs && !isBroadcast,
          );
        }
        if (isBroadcast || !isForUs) {
          await _maybeRelay(packet, excludeAddress: fromAddress);
        }

      case PacketType.leave:
        senderPeer.isDirectBle = false;
        _emitPeers();
        await _maybeRelay(packet, excludeAddress: fromAddress);

      case PacketType.noiseHandshake:
        if (isForUs) {
          await _handleNoiseHandshake(packet, senderPeer, fromAddress);
        } else {
          await _maybeRelay(packet, excludeAddress: fromAddress);
        }

      case PacketType.noiseEncrypted:
        if (isForUs) {
          await _handleNoiseEncrypted(packet, senderPeer);
        } else {
          await _maybeRelay(packet, excludeAddress: fromAddress);
        }

      case PacketType.courierEnvelope:
        final env = CourierStore.decodeCourierPayload(packet.payload);
        if (env == null) return;
        final msgIdHex = hex.encode(env.messageId16);
        final recipientHex = hex.encode(env.recipientId8);
        if (recipientHex == _identity.peerIdHex) {
          await _handleCourierForUs(msgIdHex, env.sealedNoiseX, senderPeer, fromAddress);
        } else {
          _courierStore.storeTransitEnvelope(
            messageIdHex: msgIdHex,
            recipientIdHex: recipientHex,
            sealedEnvelope: packet.payload,
            remainingCopies: max(0, env.copies - 1),
          );
          await _maybeRelay(packet, excludeAddress: fromAddress);
        }

      case PacketType.deliveryAck:
        if (isForUs && packet.payload.length == 16) {
          final ackHex = hex.encode(packet.payload);
          _courierStore.markAcked(ackHex);
          if (!_deliveryAckController.isClosed) {
            _deliveryAckController.add(ackHex);
          }
        } else {
          await _maybeRelay(packet, excludeAddress: fromAddress);
        }

      case PacketType.presencePing:
      case PacketType.directRoute:
      case PacketType.requestSync:
      case PacketType.voiceFrame:
        await _maybeRelay(packet, excludeAddress: fromAddress);

      case PacketType.announce:
      case PacketType.fragment:
        break;
    }
  }

  Future<void> _handleFileTransferPacket(
    MeshPacket packet,
    MeshPeer senderPeer, {
    required bool isPrivate,
  }) async {
    final filePkt = MeshFilePacket.decode(packet.payload);
    if (filePkt == null) return;
    final savedPath = await _persistLocalFile(filePkt.fileName, filePkt.content);
    final mediaKind = ChatMediaKind.fromMime(
      filePkt.mimeType,
      fileName: filePkt.fileName,
    );
    final displayText = switch (mediaKind) {
      ChatMediaKind.voice => 'Voice note (${filePkt.fileName})',
      ChatMediaKind.image => 'Image: ${filePkt.fileName}',
      _ =>
        'File: ${filePkt.fileName} (${(filePkt.fileSize / 1024).toStringAsFixed(1)} KB)',
    };
    _emitMessage(
      ChatMessage(
        id: _packetDigestHex(packet),
        roomId: isPrivate ? 'dm:${senderPeer.peerIdHex}' : '#mesh',
        senderIdHex: senderPeer.peerIdHex,
        senderNickname: senderPeer.nickname,
        text: displayText,
        timestampMs: packet.timestampMs,
        route: isPrivate ? DeliveryRoute.noiseDirect : DeliveryRoute.bleMesh,
        isOutgoing: false,
        isEncrypted: false,
        mediaKind: mediaKind,
        attachmentPath: savedPath,
        fileName: filePkt.fileName,
        mimeType: filePkt.mimeType,
        attachmentBytes: filePkt.fileSize,
      ),
    );
  }

  Future<void> _handleNoiseHandshake(
    MeshPacket packet,
    MeshPeer senderPeer,
    String fromAddress,
  ) async {
    final peerIdHex = senderPeer.peerIdHex;
    var slot = _handshakes[peerIdHex];

    // Simultaneous initiator tie-breaker: higher peerId yields and becomes responder.
    if (slot != null &&
        slot.handshake.isInitiator &&
        packet.payload.length == 32 + 16 &&
        _identity.peerIdHex.compareTo(peerIdHex) > 0) {
      slot.handshake.dispose();
      _handshakes.remove(peerIdHex);
      slot = null;
    }

    if (slot == null) {
      final responder = await NoiseXXHandshake.create(
        isInitiator: false,
        localStaticKeyPair: _identity.x25519KeyPair,
        prologue: Uint8List(0),
      );
      slot = _NoiseHandshakeSlot(handshake: responder, createdAt: DateTime.now());
      _handshakes[peerIdHex] = slot;
    }

    try {
      final (_, sessionFromRead) = await slot.handshake.readMessage(packet.payload);
      if (sessionFromRead != null) {
        if (!_bytesEqual(sessionFromRead.remoteStaticPublicKey, senderPeer.x25519PublicKey)) {
          sessionFromRead.dispose();
          _handshakes.remove(peerIdHex);
          return;
        }
        _installNoiseSession(peerIdHex, sessionFromRead);
        return;
      }

      if (!slot.handshake.isComplete) {
        final (replyBytes, sessionFromWrite) = await slot.handshake.writeMessage();
        await _prepareAndSendPacket(
          MeshPacket(
            type: PacketType.noiseHandshake,
            ttl: defaultTtl,
            timestampMs: DateTime.now().millisecondsSinceEpoch,
            senderId: _identity.peerId,
            recipientId: _hexToBytes(peerIdHex),
            payload: replyBytes,
            isPadded: true,
          ),
          targetPeer: senderPeer,
        );

        if (sessionFromWrite != null) {
          if (!_bytesEqual(sessionFromWrite.remoteStaticPublicKey, senderPeer.x25519PublicKey)) {
            sessionFromWrite.dispose();
            _handshakes.remove(peerIdHex);
            return;
          }
          _installNoiseSession(peerIdHex, sessionFromWrite);
        }
      }
    } on NoiseProtocolException {
      slot.handshake.dispose();
      _handshakes.remove(peerIdHex);
    }
  }

  void _installNoiseSession(String peerIdHex, NoiseSession session) {
    _handshakes.remove(peerIdHex)?.handshake.dispose();
    _noiseSessions.remove(peerIdHex)?.dispose();
    _noiseSessions[peerIdHex] = session;

    final peer = _peersById[peerIdHex];
    if (peer != null) {
      peer.noiseReady = true;
      _emitPeers();

      final queued = _pendingDirectMessages.remove(peerIdHex);
      if (queued != null) {
        for (final item in queued) {
          unawaited(
            _sendEncryptedDmText(
              recipientPeer: peer,
              session: session,
              messageId: item.id,
              text: item.text,
              timestampMs: DateTime.now().millisecondsSinceEpoch,
            ),
          );
        }
      }
      final earlyEncrypted = _pendingEncryptedBeforeSession.remove(peerIdHex);
      if (earlyEncrypted != null) {
        for (final pkt in earlyEncrypted) {
          unawaited(_handleNoiseEncrypted(pkt, peer));
        }
      }
    }
  }

  Future<void> _handleNoiseEncrypted(
    MeshPacket packet,
    MeshPeer senderPeer,
  ) async {
    final session = _noiseSessions[senderPeer.peerIdHex];
    if (session == null) {
      if (_handshakes.containsKey(senderPeer.peerIdHex)) {
        final queue = _pendingEncryptedBeforeSession.putIfAbsent(
          senderPeer.peerIdHex,
          () => <MeshPacket>[],
        );
        if (queue.length < 10) {
          queue.add(packet);
        }
      }
      return;
    }

    try {
      final plainBytes = await session.decrypt(packet.payload);
      final noisePayload = NoisePayload.decode(plainBytes);
      if (noisePayload != null) {
        await _handleNoisePayload(
          noisePayload: noisePayload,
          packet: packet,
          senderPeer: senderPeer,
          session: session,
        );
        return;
      }

      // Fallback for legacy JSON inner envelopes
      final body = jsonDecode(utf8.decode(plainBytes)) as Map<String, dynamic>;
      final text = body['t'] as String?;
      if (text == null) return;
      final msgIdHex = body['id'] as String?;
      _emitMessage(
        ChatMessage(
          id: (msgIdHex != null && msgIdHex.isNotEmpty)
              ? msgIdHex
              : _packetDigestHex(packet),
          roomId: 'dm:${senderPeer.peerIdHex}',
          senderIdHex: senderPeer.peerIdHex,
          senderNickname: senderPeer.nickname,
          text: text,
          timestampMs: (body['ts'] as num?)?.toInt() ?? packet.timestampMs,
          route: DeliveryRoute.noiseDirect,
          isOutgoing: false,
          isEncrypted: true,
        ),
      );
      if (sendDeliveryReceipts && msgIdHex != null && msgIdHex.isNotEmpty) {
        await _sendNoiseDeliveryAck(msgIdHex, senderPeer, session);
      }
    } catch (_) {
      // Reject tampered or replayed Noise ciphertext silently.
    }
  }

  Future<void> _handleNoisePayload({
    required NoisePayload noisePayload,
    required MeshPacket packet,
    required MeshPeer senderPeer,
    required NoiseSession session,
  }) async {
    switch (noisePayload.type) {
      case NoisePayloadType.privateMessage:
        final pm = PrivateMessagePacket.decode(noisePayload.data);
        if (pm == null) return;
        final favCtrl = FavoriteControlMessage.parse(pm.content);
        if (favCtrl != null) {
          _applyRemoteFavoriteNotice(senderPeer, favCtrl);
          if (sendDeliveryReceipts) {
            await _sendNoiseDeliveryAck(pm.messageId, senderPeer, session);
          }
          return;
        }
        _emitMessage(
          ChatMessage(
            id: pm.messageId,
            roomId: 'dm:${senderPeer.peerIdHex}',
            senderIdHex: senderPeer.peerIdHex,
            senderNickname: senderPeer.nickname,
            text: pm.content,
            timestampMs: packet.timestampMs,
            route: DeliveryRoute.noiseDirect,
            isOutgoing: false,
            isEncrypted: true,
          ),
        );
        if (sendDeliveryReceipts) {
          await _sendNoiseDeliveryAck(pm.messageId, senderPeer, session);
        }

      case NoisePayloadType.fileTransfer:
        final filePkt = MeshFilePacket.decode(noisePayload.data);
        if (filePkt == null) return;
        final savedPath = await _persistLocalFile(filePkt.fileName, filePkt.content);
        final mediaKind = ChatMediaKind.fromMime(
      filePkt.mimeType,
      fileName: filePkt.fileName,
    );
        final displayText = switch (mediaKind) {
          ChatMediaKind.voice => 'Voice note (${filePkt.fileName})',
          ChatMediaKind.image => 'Image: ${filePkt.fileName}',
          _ =>
            'File: ${filePkt.fileName} (${(filePkt.fileSize / 1024).toStringAsFixed(1)} KB)',
        };
        final msgId = _packetDigestHex(packet);
        _emitMessage(
          ChatMessage(
            id: msgId,
            roomId: 'dm:${senderPeer.peerIdHex}',
            senderIdHex: senderPeer.peerIdHex,
            senderNickname: senderPeer.nickname,
            text: displayText,
            timestampMs: packet.timestampMs,
            route: DeliveryRoute.noiseDirect,
            isOutgoing: false,
            isEncrypted: true,
            mediaKind: mediaKind,
            attachmentPath: savedPath,
            fileName: filePkt.fileName,
            mimeType: filePkt.mimeType,
            attachmentBytes: filePkt.fileSize,
          ),
        );
        if (sendDeliveryReceipts) {
          await _sendNoiseDeliveryAck(msgId, senderPeer, session);
        }

      case NoisePayloadType.delivered:
      case NoisePayloadType.readReceipt:
        final ackId = utf8.decode(noisePayload.data, allowMalformed: true);
        _courierStore.markAcked(ackId);
        if (!_deliveryAckController.isClosed) {
          _deliveryAckController.add(ackId);
        }

      case NoisePayloadType.verifyChallenge:
        final parsed = VerificationQrData.parseVerifyChallenge(noisePayload.data);
        if (parsed == null) return;
        final (noiseKeyHex, nonceA) = parsed;
        if (noiseKeyHex.toLowerCase() != _identity.x25519PublicKeyHex.toLowerCase()) {
          return;
        }
        final respBytes = await VerificationQrData.buildVerifyResponse(
          identity: _identity,
          noiseKeyHex: noiseKeyHex,
          nonceA: nonceA,
        );
        await _sendNoisePayload(
          recipientPeer: senderPeer,
          session: session,
          noisePayload: NoisePayload(
            type: NoisePayloadType.verifyResponse,
            data: respBytes,
          ),
        );

      case NoisePayloadType.verifyResponse:
        final resp = VerificationQrData.parseVerifyResponse(noisePayload.data);
        if (resp == null) return;
        final expectedNonce = _pendingVerifyNonces.remove(senderPeer.peerIdHex);
        if (expectedNonce == null || !_bytesEqual(expectedNonce, resp.nonceA)) {
          return;
        }
        final signerHex = hex.encode(senderPeer.ed25519PublicKey);
        final ok = await VerificationQrData.verifyResponseSignature(
          noiseKeyHex: resp.noiseKeyHex,
          nonceA: resp.nonceA,
          signature: resp.signature,
          signerPublicKeyHex: signerHex,
        );
        if (ok) {
          senderPeer.isVerified = true;
          _emitPeers();
          if (!_securityNoticeController.isClosed) {
            _securityNoticeController.add(
              'Cryptographic Noise QR verification confirmed with ${senderPeer.nickname}!',
            );
          }
        }

      case NoisePayloadType.voiceFrame:
      case NoisePayloadType.peerState:
        break;
    }
  }

  Future<void> _sendNoiseDeliveryAck(
    String messageId,
    MeshPeer senderPeer,
    NoiseSession session,
  ) async {
    await _sendNoisePayload(
      recipientPeer: senderPeer,
      session: session,
      noisePayload: NoisePayload(
        type: NoisePayloadType.delivered,
        data: Uint8List.fromList(utf8.encode(messageId)),
      ),
    );
  }

  void _applyRemoteFavoriteNotice(MeshPeer peer, FavoriteControlMessage ctrl) {
    peer.theyFavoritedUs = ctrl.isFavorite;
    if (ctrl.npub != null) {
      final npubHex = PeerIdentity.decodeNpubToHex(ctrl.npub!);
      if (npubHex != null && peer.nostrPublicKeyHex.isEmpty) {
        peer.nostrPublicKeyHex = npubHex;
        _peerIdByNostrPub[npubHex] = peer.peerIdHex;
      }
    }
    _emitPeers();
    if (!_securityNoticeController.isClosed) {
      final verb = ctrl.isFavorite ? 'favorited' : 'unfavorited';
      final note = peer.isFavorite && ctrl.isFavorite
          ? '${peer.nickname} $verb you — mutual favorite enabled for offline Nostr DMs!'
          : '${peer.nickname} $verb you.';
      _securityNoticeController.add(note);
    }
  }

  Future<void> _handleCourierForUs(
    String msgIdHex,
    Uint8List sealedNoiseX,
    MeshPeer courierOrSender,
    String fromAddress,
  ) async {
    (Uint8List, Uint8List)? opened;
    try {
      opened = await NoiseXSealedBox.open(
        recipientKeyPair: _identity.oneTimePrekeyPair,
        sealedBytes: sealedNoiseX,
        prologue: utf8.encode('shechat-courier-v2'),
      );
      await _identity.rotateOneTimePrekey();
      unawaited(broadcastAnnouncement());
    } on NoiseProtocolException {
      try {
        opened = await NoiseXSealedBox.open(
          recipientKeyPair: _identity.x25519KeyPair,
          sealedBytes: sealedNoiseX,
          prologue: utf8.encode('shechat-courier-v2'),
        );
      } on NoiseProtocolException {
        return;
      }
    }

    final (plainBytes, senderStaticPub) = opened;
    final actualSenderId = hex.encode(
      await PeerIdentity.derivePeerId(senderStaticPub),
    );
    final actualSender = _peersById[actualSenderId];

    try {
      final body = jsonDecode(utf8.decode(plainBytes)) as Map<String, dynamic>;
      final text = body['t'] as String?;
      if (text == null) return;

      _emitMessage(
        ChatMessage(
          id: 'courier-$msgIdHex',
          roomId: 'dm:$actualSenderId',
          senderIdHex: actualSenderId,
          senderNickname: actualSender?.nickname ??
              (body['n'] as String?) ??
              actualSenderId.substring(0, 8),
          text: text,
          timestampMs: (body['ts'] as num?)?.toInt() ??
              DateTime.now().millisecondsSinceEpoch,
          route: DeliveryRoute.courierStoreAndForward,
          isOutgoing: false,
          isEncrypted: true,
        ),
      );

      if (sendDeliveryReceipts) {
        final ack = await _identity.signPacket(
          MeshPacket(
            type: PacketType.deliveryAck,
            ttl: defaultTtl,
            timestampMs: DateTime.now().millisecondsSinceEpoch,
            senderId: _identity.peerId,
            recipientId: _hexToBytes(actualSenderId),
            payload: _hexToBytes(msgIdHex),
          ),
        );
        _markSeen(ack);
        await _bleTransport.broadcast(ack.encode(), excludeAddress: fromAddress);
      }
    } catch (_) {
      // Malformed courier plaintext
    }
  }

  Future<void> _persistAndEmitNostrMedia({
    required NostrIncomingMessage nostrMsg,
    required String? knownPeerId,
    required String fileName,
    required String mimeType,
    required Uint8List bytes,
    required bool encrypted,
  }) async {
    final safeName = MeshFilePacket.sanitizeFileName(fileName);
    final savedPath = await _persistLocalFile(safeName, bytes);
    final mediaKind = ChatMediaKind.fromMime(mimeType, fileName: safeName);
    final displayText = switch (mediaKind) {
      ChatMediaKind.voice => 'Voice note ($safeName)',
      ChatMediaKind.image => 'Image: $safeName',
      _ => 'File: $safeName (${(bytes.length / 1024).toStringAsFixed(1)} KB)',
    };
    if (nostrMsg.isPrivateDm) {
      final peer = knownPeerId != null ? _peersById[knownPeerId] : null;
      final roomId = knownPeerId != null
          ? 'dm:$knownPeerId'
          : 'dm:nostr:${nostrMsg.senderPubkey}';
      _emitMessage(
        ChatMessage(
          id: nostrMsg.eventId,
          roomId: roomId,
          senderIdHex: knownPeerId ?? nostrMsg.senderPubkey,
          senderNickname: peer?.nickname ??
              nostrMsg.nickname ??
              nostrMsg.senderPubkey.substring(0, 8),
          text: displayText,
          timestampMs: nostrMsg.timestampMs,
          route: DeliveryRoute.nostrRelay,
          isOutgoing: false,
          isEncrypted: encrypted,
          mediaKind: mediaKind,
          attachmentPath: savedPath,
          fileName: safeName,
          mimeType: mimeType,
          attachmentBytes: bytes.length,
        ),
      );
    } else if (nostrMsg.geohash != null) {
      _emitMessage(
        ChatMessage(
          id: nostrMsg.eventId,
          roomId: '#geo-${nostrMsg.geohash}',
          senderIdHex: knownPeerId ?? nostrMsg.senderPubkey,
          senderNickname:
              nostrMsg.nickname ?? nostrMsg.senderPubkey.substring(0, 8),
          text: displayText,
          timestampMs: nostrMsg.timestampMs,
          route: DeliveryRoute.nostrRelay,
          isOutgoing: false,
          isEncrypted: encrypted,
          mediaKind: mediaKind,
          attachmentPath: savedPath,
          fileName: safeName,
          mimeType: mimeType,
          attachmentBytes: bytes.length,
        ),
      );
    }
  }

  Future<void> _handleNostrMessage(NostrIncomingMessage nostrMsg) async {
    if (_disposed) return;
    if (nostrMsg.senderPubkey == _identity.nostrPublicKeyHex) return;

    final knownPeerId =
        nostrMsg.senderPeerIdHex ?? _peerIdByNostrPub[nostrMsg.senderPubkey];
    if (knownPeerId != null && _blockedPeerIds.contains(knownPeerId)) return;

    if (nostrMsg.ackMessageId != null) {
      _courierStore.markAcked(nostrMsg.ackMessageId!);
      if (!_deliveryAckController.isClosed) {
        _deliveryAckController.add(nostrMsg.ackMessageId!);
      }
      return;
    }

    Uint8List? fileBytes = nostrMsg.embeddedFilePacketBytes;
    if (fileBytes == null && nostrMsg.embeddedFragmentPacket != null) {
      final reassembled = _fragmentManager.acceptFragment(
        nostrMsg.embeddedFragmentPacket!,
      );
      if (reassembled == null) return; // Wait for remaining Nostr chunks.
      if (reassembled.type == PacketType.fileTransfer) {
        fileBytes = reassembled.payload;
      } else if (reassembled.type == PacketType.noiseEncrypted) {
        final np = NoisePayload.decode(reassembled.payload);
        if (np != null && np.type == NoisePayloadType.fileTransfer) {
          fileBytes = np.data;
        }
      }
    }

    if (fileBytes != null) {
      final filePkt = MeshFilePacket.decode(fileBytes);
      if (filePkt == null) return;
      await _persistAndEmitNostrMedia(
        nostrMsg: nostrMsg,
        knownPeerId: knownPeerId,
        fileName: filePkt.fileName,
        mimeType: filePkt.mimeType,
        bytes: filePkt.content,
        encrypted: nostrMsg.isPrivateDm,
      );
      return;
    }

    final blossom = BlossomDescriptor.tryDecodeWire(nostrMsg.text);
    if (blossom != null && blossomEnabled) {
      try {
        final plainBytes = await _blossomClient.downloadAndDecrypt(
          blossom,
          routedOverTor: _nostrPool?.isTorProxyActive ?? false,
        );
        await _persistAndEmitNostrMedia(
          nostrMsg: nostrMsg,
          knownPeerId: knownPeerId,
          fileName: blossom.fileName,
          mimeType: blossom.mimeType,
          bytes: plainBytes,
          encrypted: true,
        );
      } catch (e) {
        if (!_securityNoticeController.isClosed) {
          _securityNoticeController.add('Blossom attachment download blocked/failed: $e');
        }
      }
      return;
    }

    if (nostrMsg.isPrivateDm) {
      final peer = knownPeerId != null ? _peersById[knownPeerId] : null;
      final favCtrl = FavoriteControlMessage.parse(nostrMsg.text);
      if (favCtrl != null && peer != null) {
        _applyRemoteFavoriteNotice(peer, favCtrl);
        return;
      }

      final roomId = knownPeerId != null
          ? 'dm:$knownPeerId'
          : 'dm:nostr:${nostrMsg.senderPubkey}';
      _emitMessage(
        ChatMessage(
          id: nostrMsg.eventId,
          roomId: roomId,
          senderIdHex: knownPeerId ?? nostrMsg.senderPubkey,
          senderNickname: peer?.nickname ??
              nostrMsg.nickname ??
              nostrMsg.senderPubkey.substring(0, 8),
          text: nostrMsg.text,
          timestampMs: nostrMsg.timestampMs,
          route: DeliveryRoute.nostrRelay,
          isOutgoing: false,
          isEncrypted: true,
        ),
      );
    } else if (nostrMsg.geohash != null) {
      _emitMessage(
        ChatMessage(
          id: nostrMsg.eventId,
          roomId: '#geo-${nostrMsg.geohash}',
          senderIdHex: nostrMsg.senderPubkey,
          senderNickname:
              nostrMsg.nickname ?? nostrMsg.senderPubkey.substring(0, 8),
          text: nostrMsg.text,
          timestampMs: nostrMsg.timestampMs,
          route: DeliveryRoute.nostrRelay,
          isOutgoing: false,
        ),
      );
    }
  }

  Future<void> _handlePublicChannelPacket(
    MeshPacket packet,
    MeshPeer senderPeer,
    Uint8List rawBytes,
  ) async {
    final textOrJson = utf8.decode(packet.payload, allowMalformed: true);
    if (textOrJson.trimLeft().startsWith('{')) {
      try {
        final rawMap = jsonDecode(textOrJson) as Map<String, dynamic>;
        final channel = rawMap['c'] as String?;
        if (channel != null) {
          final norm = NoiseChannelEncryption.normalizeChannel(channel);
          if (rawMap['enc'] == 'gcm1' && rawMap['ct'] is String) {
            final ctBytes = base64Decode(rawMap['ct'] as String);
            final decrypted = await _channelEncryption.decryptChannelMessage(
              Uint8List.fromList(ctBytes),
              norm,
            );
            if (decrypted == null) return;
            _courierStore.recordPublicGossip(rawBytes, packet.timestampMs);
            _emitMessage(
              ChatMessage(
                id: _packetDigestHex(packet),
                roomId: norm,
                senderIdHex: senderPeer.peerIdHex,
                senderNickname: senderPeer.nickname,
                text: decrypted,
                timestampMs: packet.timestampMs,
                route: DeliveryRoute.bleMesh,
                isOutgoing: false,
                isEncrypted: true,
              ),
            );
            return;
          }
          if (rawMap['t'] is String) {
            _courierStore.recordPublicGossip(rawBytes, packet.timestampMs);
            _emitMessage(
              ChatMessage(
                id: _packetDigestHex(packet),
                roomId: norm,
                senderIdHex: senderPeer.peerIdHex,
                senderNickname: senderPeer.nickname,
                text: rawMap['t'] as String,
                timestampMs: packet.timestampMs,
                route: DeliveryRoute.bleMesh,
                isOutgoing: false,
              ),
            );
            return;
          }
        }
      } catch (_) {
        // Fall through to plain UTF-8 text or locked-channel binary check
      }
    }

    // Check raw AES-GCM encrypted payload if we hold locked channel keys.
    for (final lockedRoom in _channelEncryption.lockedChannelNames) {
      final plain = await _channelEncryption.decryptChannelMessage(
        packet.payload,
        lockedRoom,
      );
      if (plain != null) {
        _courierStore.recordPublicGossip(rawBytes, packet.timestampMs);
        _emitMessage(
          ChatMessage(
            id: _packetDigestHex(packet),
            roomId: lockedRoom,
            senderIdHex: senderPeer.peerIdHex,
            senderNickname: senderPeer.nickname,
            text: plain,
            timestampMs: packet.timestampMs,
            route: DeliveryRoute.bleMesh,
            isOutgoing: false,
            isEncrypted: true,
          ),
        );
        return;
      }
    }

    // Wire-compatible plain UTF-8 `#mesh` broadcast text.
    if (textOrJson.isNotEmpty) {
      _courierStore.recordPublicGossip(rawBytes, packet.timestampMs);
      _emitMessage(
        ChatMessage(
          id: _packetDigestHex(packet),
          roomId: '#mesh',
          senderIdHex: senderPeer.peerIdHex,
          senderNickname: senderPeer.nickname,
          text: textOrJson,
          timestampMs: packet.timestampMs,
          route: DeliveryRoute.bleMesh,
          isOutgoing: false,
        ),
      );
    }
  }

  /// Controlled broadcast & source-routed relay with graph-density TTL clamping.
  Future<void> _maybeRelay(
    MeshPacket packet, {
    required String excludeAddress,
  }) async {
    if (_disposed || !relayEnabled || packet.ttl <= 1) return;
    final linkCount = _bleTransport.connectedAddresses.length;
    if (linkCount <= 1 && _bleTransport.connectedAddresses.contains(excludeAddress)) {
      return;
    }
    var nextTtl = packet.ttl - 1;
    if (linkCount >= denseGraphLinkThreshold && nextTtl > denseGraphMaxTtl) {
      nextTtl = denseGraphMaxTtl;
    }
    if (nextTtl <= 0) return;

    if (enableRelayJitter) {
      final maxJitter = linkCount >= denseGraphLinkThreshold ? 220 : 90;
      final jitterMs = 10 + _rng.nextInt(maxJitter - 9);
      await Future<void>.delayed(Duration(milliseconds: jitterMs));
      if (_disposed) return;
    }

    final relayed = packet.copyWith(ttl: nextTtl);

    // If packet carries a v2 source route and we know the next hop's BLE link, unicast!
    final route = relayed.sourceRoute;
    if (route != null && route.isNotEmpty) {
      final myHex = _identity.peerIdHex;
      final hopHexes = route.map(hex.encode).toList(growable: false);
      final myIdx = hopHexes.indexOf(myHex);
      if (myIdx >= 0) {
        final nextHopHex = (myIdx + 1 < hopHexes.length)
            ? hopHexes[myIdx + 1]
            : (relayed.recipientId != null ? hex.encode(relayed.recipientId!) : null);
        final nextPeer = nextHopHex != null ? _peersById[nextHopHex] : null;
        if (nextPeer?.bleAddress != null &&
            nextPeer!.bleAddress != excludeAddress &&
            _bleTransport.connectedAddresses.contains(nextPeer.bleAddress)) {
          await _bleTransport.sendToAddress(
            nextPeer.bleAddress!,
            relayed.encode(padding: relayed.type.shouldPadForBle),
          );
          return;
        }
      }
    }

    await _bleTransport.broadcast(
      relayed.encode(padding: relayed.type.shouldPadForBle),
      excludeAddress: excludeAddress,
    );
  }

  String _packetDigestHex(MeshPacket packet) {
    final payloadDigest = sha256.convert(packet.payload).bytes;
    final builder = BytesBuilder(copy: false)
      ..add(packet.senderId)
      ..addByte(packet.type.code)
      ..add(
        (ByteData(8)..setUint64(0, packet.timestampMs, Endian.big))
            .buffer
            .asUint8List(),
      )
      ..add(payloadDigest);
    return hex.encode(sha256.convert(builder.toBytes()).bytes);
  }

  bool _isDuplicate(MeshPacket packet) {
    final now = DateTime.now();
    _seenPackets.removeWhere((_, seenAt) => now.difference(seenAt) > dedupExpiry);
    return _seenPackets.containsKey(_packetDigestHex(packet));
  }

  void _markSeen(MeshPacket packet) {
    final key = _packetDigestHex(packet);
    if (_seenPackets.containsKey(key)) {
      _seenPackets.remove(key);
    }
    while (_seenPackets.length >= maxDedupEntries) {
      _seenPackets.remove(_seenPackets.keys.first);
    }
    _seenPackets[key] = DateTime.now();
  }

  void _emitMessage(ChatMessage msg) {
    if (!_messageController.isClosed) {
      _messageController.add(msg);
    }
  }

  void _emitPeers() {
    if (!_peersController.isClosed) {
      final sorted = _peersById.values.toList()
        ..sort((a, b) {
          if (a.isDirectBle != b.isDirectBle) {
            return a.isDirectBle ? -1 : 1;
          }
          return b.lastSeen.compareTo(a.lastSeen);
        });
      _peersController.add(sorted);
    }
  }

  static Uint8List _hexToBytes(String hexStr) =>
      Uint8List.fromList(hex.decode(hexStr));

  static bool _bytesEqual(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  Future<void> dispose() async {
    _disposed = true;
    _announceTimer?.cancel();
    _coverTrafficTimer?.cancel();
    await _bleSub?.cancel();
    await _nostrSub?.cancel();
    for (final s in _noiseSessions.values) {
      s.dispose();
    }
    _noiseSessions.clear();
    for (final h in _handshakes.values) {
      h.handshake.dispose();
    }
    _handshakes.clear();
    _fragmentManager.clear();
    _channelEncryption.clear();
    _courierStore.clear();
    await _bleTransport.dispose();
    if (_nostrPool != null) {
      await _nostrPool.dispose();
    }
    await _messageController.close();
    await _peersController.close();
    await _adapterController.close();
    await _deliveryAckController.close();
    await _securityNoticeController.close();
  }
}
