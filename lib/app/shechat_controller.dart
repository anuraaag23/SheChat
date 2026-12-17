import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, Platform;

import 'package:flutter/foundation.dart';
import 'package:permission_handler/permission_handler.dart';

import '../core/ble/native_ble_transport.dart';
import '../core/cashu/cashu_wallet.dart';
import '../core/crypto/identity_keys.dart';
import '../core/crypto/local_vault.dart';
import '../core/mesh/irc_commands.dart';
import '../core/mesh/media_qr_bridge.dart';
import '../core/mesh/mesh_router.dart';
import '../core/mesh/mesh_transport.dart';
import '../core/nostr/blossom_client.dart';
import '../core/nostr/geohash.dart';
import '../core/nostr/nostr_client.dart';
import '../core/nostr/tor_proxy.dart';
import '../core/perf/display_perf.dart';

/// Abstraction for runtime BLE/location/camera/mic permission requests so tests run cleanly.
abstract interface class PermissionRequester {
  Future<bool> hasBlePermissions();
  Future<bool> requestBlePermissions();
  Future<bool> requestCameraPermission();
  Future<bool> requestMicrophonePermission();
  Future<bool> requestNotificationPermission();
}

class DevicePermissionRequester implements PermissionRequester {
  const DevicePermissionRequester();

  @override
  Future<bool> requestNotificationPermission() async {
    if (kIsWeb) return false;
    if (!Platform.isAndroid && !Platform.isIOS) return true;
    final status = await Permission.notification.request();
    return status.isGranted;
  }

  @override
  Future<bool> requestCameraPermission() async {
    if (kIsWeb) return false;
    if (!Platform.isAndroid && !Platform.isIOS) return true;
    final status = await Permission.camera.request();
    return status.isGranted;
  }

  @override
  Future<bool> requestMicrophonePermission() async {
    if (kIsWeb) return false;
    if (!Platform.isAndroid && !Platform.isIOS) return true;
    final status = await Permission.microphone.request();
    return status.isGranted;
  }

  @override
  Future<bool> hasBlePermissions() async {
    if (kIsWeb) return false;
    if (Platform.isAndroid) {
      final scan = await Permission.bluetoothScan.isGranted;
      final adv = await Permission.bluetoothAdvertise.isGranted;
      final conn = await Permission.bluetoothConnect.isGranted;
      if (scan && adv && conn) return true;
      // Fallback for Android <= 11 where location grants BLE scanning.
      final loc = await Permission.locationWhenInUse.isGranted;
      final bt = await Permission.bluetooth.isGranted;
      return loc && bt;
    }
    if (Platform.isIOS) {
      return await Permission.bluetooth.isGranted;
    }
    return true;
  }

  @override
  Future<bool> requestBlePermissions() async {
    if (kIsWeb) return false;
    if (Platform.isAndroid) {
      final statuses = await <Permission>[
        Permission.bluetoothScan,
        Permission.bluetoothAdvertise,
        Permission.bluetoothConnect,
        Permission.locationWhenInUse,
      ].request();
      final modernOk = (statuses[Permission.bluetoothScan]?.isGranted ?? false) &&
          (statuses[Permission.bluetoothAdvertise]?.isGranted ?? false) &&
          (statuses[Permission.bluetoothConnect]?.isGranted ?? false);
      if (modernOk) return true;
      return (statuses[Permission.locationWhenInUse]?.isGranted ?? false) &&
          (await Permission.bluetooth.request().isGranted);
    }
    if (Platform.isIOS) {
      final status = await Permission.bluetooth.request();
      return status.isGranted;
    }
    return true;
  }
}

class SheChatController extends ChangeNotifier {
  SheChatController({
    LocalVault? vault,
    MeshTransport? bleTransport,
    NostrRelayPool? nostrPool,
    TorController? torController,
    MediaQrBridge? mediaQrBridge,
    PermissionRequester? permissions,
    DisplayPerfMonitor? displayPerf,
    BlossomClient? blossomClient,
    CashuWallet? cashuWallet,
    this.connectNostrOnStart = true,
    this.connectTorOnStart,
  }) : _vault = vault ?? LocalVault(),
       _bleTransport = bleTransport ?? NativeBleTransport(),
       _torController = torController ?? TorController(),
       _mediaQr = mediaQrBridge ?? MediaQrBridge(),
       _permissions = permissions ?? const DevicePermissionRequester(),
       _displayPerf = displayPerf ?? DisplayPerfMonitor() {
    _nostrPool =
        nostrPool ?? NostrRelayPool(torController: _torController);
    _blossomClient =
        blossomClient ?? BlossomClient(httpClientFactory: _torController.createHttpClient);
    _cashuWallet =
        cashuWallet ?? CashuWallet(httpClientFactory: _torController.createHttpClient);
  }

  static const String defaultRoomId = '#mesh';
  static const String _cashuVaultKey = 'shechat_cashu_wallet_v1';

  final LocalVault _vault;
  final MeshTransport _bleTransport;
  final TorController _torController;
  final MediaQrBridge _mediaQr;
  late final NostrRelayPool _nostrPool;
  late final BlossomClient _blossomClient;
  late final CashuWallet _cashuWallet;
  final PermissionRequester _permissions;
  final DisplayPerfMonitor _displayPerf;
  final bool connectNostrOnStart;
  final bool? connectTorOnStart;

  MeshRouter? _router;
  VaultMode _vaultMode = VaultMode.everyday;
  String _nickname = 'anon';
  String _activeRoomId = defaultRoomId;
  String? _openChatRoomId;
  int _activeTabIndex = 0;
  bool _onboardingComplete = false;
  bool _relayEnabled = true;
  bool _autoDelete24h = false;
  bool _deliveryReceiptsEnabled = true;
  bool _nostrEnabled = true;
  bool _coverTrafficEnabled = true;
  bool _blossomEnabled = true;
  String _blossomServerUrl = BlossomClient.defaultServerUrl;
  int _powDifficulty = 8;
  int _minIncomingPowDifficulty = 0;
  String _blePowerMode = 'auto';
  double _glassTransparency = 0.64;
  bool _initialized = false;
  bool _hasPermissions = true;
  int _nostrRelayCount = 0;
  bool _isRecordingVoice = false;
  String? _playingAudioPath;
  bool _isAppForeground = true;
  final List<({String title, String body, String roomId})>
      _dispatchedNotifications =
      <({String title, String body, String roomId})>[];
  TorStatus _torStatus = const TorStatus();
  BleAdapterState _bleState = BleAdapterState.unknown;

  final List<String> _rooms = <String>[defaultRoomId];
  final Map<String, List<ChatMessage>> _messagesByRoom =
      <String, List<ChatMessage>>{defaultRoomId: <ChatMessage>[]};
  final Map<String, int> _unreadByRoom = <String, int>{};
  final List<MeshPeer> _peers = <MeshPeer>[];

  StreamSubscription<ChatMessage>? _msgSub;
  StreamSubscription<List<MeshPeer>>? _peerSub;
  StreamSubscription<BleAdapterState>? _adapterSub;
  StreamSubscription<String>? _ackSub;
  StreamSubscription<String>? _secNoticeSub;
  StreamSubscription<int>? _nostrCountSub;
  StreamSubscription<TorStatus>? _torSub;
  Timer? _saveDebounce;

  bool get initialized => _initialized;
  bool get onboardingComplete => _onboardingComplete;
  int get activeTabIndex => _activeTabIndex;
  String? get openChatRoomId => _openChatRoomId;
  bool get relayEnabled => _relayEnabled;
  bool get autoDelete24h => _autoDelete24h;
  bool get deliveryReceiptsEnabled => _deliveryReceiptsEnabled;
  bool get nostrEnabled => _nostrEnabled;
  bool get coverTrafficEnabled => _coverTrafficEnabled;
  bool get blossomEnabled => _blossomEnabled;
  String get blossomServerUrl => _blossomServerUrl;
  int get powDifficulty => _powDifficulty;
  int get minIncomingPowDifficulty => _minIncomingPowDifficulty;
  CashuWallet get cashuWallet => _cashuWallet;
  int get cashuBalanceSats => _cashuWallet.balanceSats;
  String get cashuMintUrl => _cashuWallet.preferredMintUrl;
  String get blePowerMode => _blePowerMode;
  double get glassTransparency => _glassTransparency;
  VaultMode get vaultMode => _vaultMode;
  String get nickname => _nickname;
  String get activeRoomId => _activeRoomId;
  bool get hasBlePermissions => _hasPermissions;
  int get nostrRelayCount => _nostrRelayCount;
  bool get isRecordingVoice => _isRecordingVoice;
  String? get playingAudioPath => _playingAudioPath;
  bool get isAppForeground => _isAppForeground;
  List<({String title, String body, String roomId})> get dispatchedNotifications =>
      List<({String title, String body, String roomId})>.unmodifiable(
        _dispatchedNotifications,
      );
  TorStatus get torStatus => _torStatus;
  BleAdapterState get bleState => _bleState;
  List<String> get rooms => List<String>.unmodifiable(_rooms);
  Set<String> get lockedChannels =>
      _router?.lockedChannelNames ?? const <String>{};
  List<MeshPeer> get peers => List<MeshPeer>.unmodifiable(_peers);
  PeerIdentity? get identity => _router?.identity;
  ValueListenable<DisplayPerfSnapshot> get displayPerf => _displayPerf.notifier;
  int get unreadTotal => _unreadByRoom.values.fold(0, (a, b) => a + b);
  int get chatUnreadTotal => _unreadByRoom.entries
      .where((e) => e.key.startsWith('dm:'))
      .fold(0, (a, e) => a + e.value);
  int get channelUnreadTotal => _unreadByRoom.entries
      .where((e) => !e.key.startsWith('dm:'))
      .fold(0, (a, e) => a + e.value);

  int unreadFor(String roomId) => _unreadByRoom[roomId] ?? 0;

  List<ChatMessage> messagesFor(String roomId) =>
      List<ChatMessage>.unmodifiable(_messagesByRoom[roomId] ?? const <ChatMessage>[]);

  Future<void> initialize() async {
    if (_initialized) return;

    _vaultMode = await _vault.loadMode();
    VaultSnapshot? snapshot;
    if (_vaultMode == VaultMode.everyday) {
      snapshot = await _vault.loadEverydayState();
    }

    final identity = snapshot?.identity ?? await PeerIdentity.generate();
    _nickname = snapshot?.nickname ?? 'peer-${identity.shortFingerprint.substring(0, 4).toLowerCase()}';
    _onboardingComplete = snapshot != null;
    _nostrEnabled = connectNostrOnStart;

    if (snapshot != null) {
      for (final rawMsg in snapshot.messages) {
        final msg = ChatMessage.tryFromJson(rawMsg);
        if (msg != null) {
          _ensureRoom(msg.roomId);
          _messagesByRoom[msg.roomId]!.add(msg);
        }
      }
      final savedCashu = await _vault.readAuxiliarySecret(_cashuVaultKey);
      if (savedCashu != null && savedCashu.isNotEmpty) {
        _cashuWallet.loadFromVaultJson(savedCashu);
      }
    }

    final attachmentsDir =
        _vaultMode == VaultMode.everyday ? await _mediaQr.getMediaDir() : null;
    _mediaQr.onAudioCompleted = () {
      if (_playingAudioPath != null) {
        _playingAudioPath = null;
        notifyListeners();
      }
    };
    _mediaQr.onNotificationOpened = (roomId) {
      if (_onboardingComplete) {
        openChat(roomId);
      }
    };

    final router = MeshRouter(
      identity: identity,
      nickname: _nickname,
      bleTransport: _bleTransport,
      nostrPool: _nostrPool,
      blossomClient: _blossomClient,
      attachmentsDirPath: attachmentsDir,
    );
    _router = router;

    if (snapshot != null) {
      final restoredPeers = snapshot.peers
          .map(MeshPeer.tryFromJson)
          .whereType<MeshPeer>();
      router.seedKnownPeers(restoredPeers);
      _peers
        ..clear()
        ..addAll(router.peers);
      _mergeNostrThreadsForPeers(_peers);
    }

    router.relayEnabled = _relayEnabled;
    router.sendDeliveryReceipts = _deliveryReceiptsEnabled;
    router.coverTrafficEnabled = _coverTrafficEnabled;
    router.blossomEnabled = _blossomEnabled;
    router.blossomServerUrl = _blossomServerUrl;
    _nostrPool.powDifficulty = _powDifficulty;
    _nostrPool.minIncomingPowDifficulty = _minIncomingPowDifficulty;
    _msgSub = router.messages.listen(_onRouterMessage);
    _ackSub = router.deliveryAcks.listen(_onDeliveryAck);
    _secNoticeSub = router.securityNotices.listen((note) {
      _addSystemMessage(_openChatRoomId ?? _activeRoomId, note);
      notifyListeners();
    });
    _peerSub = router.peerUpdates.listen((list) {
      _peers
        ..clear()
        ..addAll(list);
      _mergeNostrThreadsForPeers(_peers);
      notifyListeners();
      _schedulePersist();
    });
    _adapterSub = router.adapterUpdates.listen((state) {
      _bleState = state;
      notifyListeners();
    });
    _nostrCountSub = _nostrPool.connectedCountStream.listen((count) {
      _nostrRelayCount = count;
      notifyListeners();
    });
    _torSub = _torController.statusStream.listen((status) {
      _torStatus = status;
      _cashuWallet.setRoutedOverTor(status.isReady);
      if (status.isReady && !_nostrPool.isTorProxyActive) {
        _nostrPool.configureTorProxy(
          torController: _torController,
          socksHost: status.socksHost,
          socksPort: status.socksPort,
        );
        if (_nostrEnabled) {
          unawaited(reconnectNostrRelays());
        }
      }
      notifyListeners();
    });

    _hasPermissions = await _permissions.hasBlePermissions();
    unawaited(_permissions.requestNotificationPermission());
    await _displayPerf.initialize();
    await router.start(connectNostr: connectNostrOnStart);
    for (final r in _rooms) {
      _ensureGeohashSubscribed(r);
    }
    _bleState = router.bleAdapterState;
    _initialized = true;

    final shouldAutoTor = connectTorOnStart ?? connectNostrOnStart;
    if (shouldAutoTor) {
      unawaited(setTorEnabled(true));
    }

    final launchRoom = await _mediaQr.getInitialNotificationRoom();
    if (launchRoom != null && launchRoom.isNotEmpty && _onboardingComplete) {
      _ensureRoom(launchRoom);
      _activeRoomId = launchRoom;
      _openChatRoomId = launchRoom;
      _unreadByRoom[launchRoom] = 0;
    }

    _addSystemMessage(
      defaultRoomId,
      'SheChat online as $_nickname (${identity.shortFingerprint}). '
      'Mode: ${_vaultMode.name.toUpperCase()}. Type /help for IRC commands.',
    );

    if (_vaultMode == VaultMode.everyday && snapshot == null) {
      await _persistIfEveryday();
    }
    notifyListeners();
  }

  Future<void> requestPermissionsAndRestartMesh() async {
    final granted = await _permissions.requestBlePermissions();
    _hasPermissions = granted;
    if (granted && _router != null) {
      await _bleTransport.start();
      await _router!.broadcastAnnouncement();
      _bleState = _router!.bleAdapterState;
    }
    notifyListeners();
  }

  Future<void> completeOnboarding(String chosenNickname) async {
    final trimmed = chosenNickname.trim();
    if (trimmed.isNotEmpty) {
      await setNickname(trimmed);
    }
    _onboardingComplete = true;
    await _persistIfEveryday();
    notifyListeners();
    if (!_hasPermissions) {
      unawaited(requestPermissionsAndRestartMesh());
    }
  }

  void setAppForeground(bool foreground) {
    _isAppForeground = foreground;
  }

  Future<void> refreshMeshOnResume() async {
    final granted = await _permissions.hasBlePermissions();
    final permChanged = granted != _hasPermissions;
    _hasPermissions = granted;
    if (granted && _router != null) {
      await _bleTransport.start();
      _bleState = _router!.bleAdapterState;
      if (_bleState == BleAdapterState.poweredOn) {
        await _router!.broadcastAnnouncement();
      }
    } else if (_router != null) {
      _bleState = _router!.bleAdapterState;
    }
    if (permChanged || _router != null) {
      notifyListeners();
    }
  }

  void setTab(int index) {
    _activeTabIndex = index.clamp(0, 3);
    _openChatRoomId = null;
    notifyListeners();
  }

  void _ensureGeohashSubscribed(String roomId) {
    if (_nostrEnabled && roomId.startsWith('#geo-') && roomId.length > 5) {
      _nostrPool.subscribeGeohash(roomId.substring(5));
    }
  }

  void openChat(String roomId) {
    _ensureRoom(roomId);
    _ensureGeohashSubscribed(roomId);
    _activeRoomId = roomId;
    _openChatRoomId = roomId;
    _unreadByRoom[roomId] = 0;
    notifyListeners();
  }

  void closeChat() {
    _openChatRoomId = null;
    notifyListeners();
  }

  Future<void> setNickname(String nextNickname) async {
    final clean = nextNickname.trim();
    if (clean.isEmpty) return;
    _nickname = clean.length > 32 ? clean.substring(0, 32) : clean;
    if (_router != null) {
      _router!.nickname = _nickname;
      await _router!.broadcastAnnouncement();
    }
    await _persistIfEveryday();
    notifyListeners();
  }

  void setRelayEnabled(bool enabled) {
    _relayEnabled = enabled;
    if (_router != null) {
      _router!.relayEnabled = enabled;
    }
    notifyListeners();
  }

  void setAutoDelete24h(bool enabled) {
    _autoDelete24h = enabled;
    if (enabled) {
      purgeExpiredMessages();
    }
    notifyListeners();
  }

  void setDeliveryReceiptsEnabled(bool enabled) {
    _deliveryReceiptsEnabled = enabled;
    if (_router != null) {
      _router!.sendDeliveryReceipts = enabled;
    }
    notifyListeners();
  }

  /// Removes non-system messages older than 24 hours across all rooms.
  int purgeExpiredMessages({DateTime? now}) {
    final cutoffMs = (now ?? DateTime.now())
        .subtract(const Duration(hours: 24))
        .millisecondsSinceEpoch;
    var removed = 0;
    for (final list in _messagesByRoom.values) {
      final before = list.length;
      list.removeWhere((m) => !m.isSystem && m.timestampMs < cutoffMs);
      removed += before - list.length;
    }
    if (removed > 0) {
      _schedulePersist();
      notifyListeners();
    }
    return removed;
  }

  Future<void> setNostrEnabled(bool enabled) async {
    _nostrEnabled = enabled;
    if (enabled) {
      await reconnectNostrRelays();
    } else {
      await _nostrPool.disconnect();
    }
    notifyListeners();
  }

  void setCoverTrafficEnabled(bool enabled) {
    _coverTrafficEnabled = enabled;
    if (_router != null) {
      _router!.coverTrafficEnabled = enabled;
    }
    notifyListeners();
  }

  void setBlossomEnabled(bool enabled) {
    _blossomEnabled = enabled;
    if (_router != null) {
      _router!.blossomEnabled = enabled;
    }
    notifyListeners();
  }

  String? setBlossomServerUrl(String rawUrl) {
    try {
      RemoteUrlSecurity.validateHttpsUrl(rawUrl);
      final normalized = rawUrl.trim().replaceAll(RegExp(r'/+$'), '');
      _blossomServerUrl = normalized;
      if (_router != null) {
        _router!.blossomServerUrl = normalized;
      }
      notifyListeners();
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  void setPowDifficulty(int bits) {
    _powDifficulty = bits.clamp(0, 16);
    _nostrPool.powDifficulty = _powDifficulty;
    notifyListeners();
  }

  void setMinIncomingPowDifficulty(int bits) {
    _minIncomingPowDifficulty = bits.clamp(0, 16);
    _nostrPool.minIncomingPowDifficulty = _minIncomingPowDifficulty;
    notifyListeners();
  }

  String? setCashuMintUrl(String rawUrl) {
    try {
      _cashuWallet.preferredMintUrl = rawUrl;
      _schedulePersist();
      notifyListeners();
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  Future<CashuClaimResult> claimCashuToken(
    String rawToken, {
    String? roomId,
  }) async {
    final result = await _cashuWallet.claimToken(rawToken);
    if (result.status == CashuClaimStatus.claimed) {
      _schedulePersist();
    }
    final targetRoom = roomId ?? _openChatRoomId ?? _activeRoomId;
    _addSystemMessage(targetRoom, result.message);
    notifyListeners();
    return result;
  }

  Future<bool> sendCashuPayment({
    required int amountSats,
    String? roomId,
    String? memo,
  }) async {
    final targetRoom = roomId ?? _openChatRoomId ?? _activeRoomId;
    try {
      final token = await _cashuWallet.createSendToken(
        amountSats,
        memo: memo,
      );
      await _sendToRoom(targetRoom, token.rawToken);
      _schedulePersist();
      notifyListeners();
      return true;
    } catch (e) {
      _addSystemMessage(targetRoom, 'Cashu send failed: $e');
      notifyListeners();
      return false;
    }
  }

  Future<void> setBlePowerMode(String mode) async {
    _blePowerMode = mode;
    await _bleTransport.configureBle(powerMode: mode);
    notifyListeners();
  }

  Future<void> setTorEnabled(bool enabled) async {
    if (enabled) {
      final status = await _torController.enableTor();
      _torStatus = status;
      if (status.isReady) {
        _nostrPool.configureTorProxy(
          torController: _torController,
          socksHost: status.socksHost,
          socksPort: status.socksPort,
        );
        if (_nostrEnabled) await reconnectNostrRelays();
      }
    } else {
      _torStatus = await _torController.disableTor();
      _nostrPool.configureTorProxy(socksHost: null, socksPort: null);
      if (_nostrEnabled) await reconnectNostrRelays();
    }
    notifyListeners();
  }

  Future<void> togglePeerFavorite(String peerIdHex) async {
    await _router?.togglePeerFavorite(peerIdHex);
    _schedulePersist();
    notifyListeners();
  }

  void setPeerBlocked(String peerIdHex, bool blocked) {
    _router?.setPeerBlocked(peerIdHex, blocked);
    _schedulePersist();
    notifyListeners();
  }

  Future<String?> buildMyVerifyQrUri() async {
    final id = _router?.identity;
    if (id == null) return null;
    return VerificationQrData.buildSignedQrUri(
      identity: id,
      nickname: _nickname,
    );
  }

  Future<({bool valid, String message, MeshPeer? peer})> verifyScannedQrUri(
    String rawUri,
  ) async {
    final qr = await VerificationQrData.verifyScannedQr(rawUri);
    if (qr == null) {
      return (
        valid: false,
        message: 'Invalid, expired (>5 min), or forged verification QR code.',
        peer: null,
      );
    }
    final router = _router;
    if (router == null) {
      return (valid: false, message: 'Mesh router offline.', peer: null);
    }
    final peer = await router.verifyPeerFromQr(qr);
    _schedulePersist();
    notifyListeners();
    return (
      valid: true,
      message: 'Verified ${qr.nickname} (${peer?.shortId ?? ''}) via Ed25519!',
      peer: peer,
    );
  }

  Future<bool> scanAndVerifyPeerQr() async {
    final granted = await _permissions.requestCameraPermission();
    if (!granted) {
      _addSystemMessage(
        _openChatRoomId ?? _activeRoomId,
        'Camera permission is needed to scan verification QR codes.',
      );
      notifyListeners();
      return false;
    }
    final raw = await _mediaQr.scanQrCode();
    if (raw == null || raw.isEmpty) return false;
    final res = await verifyScannedQrUri(raw);
    _addSystemMessage(_openChatRoomId ?? _activeRoomId, res.message);
    notifyListeners();
    return res.valid;
  }

  Future<void> pickAndSendImage(String roomId) async {
    try {
      final payload = await _mediaQr.pickImage();
      if (payload == null || _router == null) return;
      await sendAttachment(
        roomId: roomId,
        fileName: payload.fileName,
        mimeType: payload.mimeType,
        bytes: payload.bytes,
        localPreviewPath: payload.path,
      );
    } catch (e) {
      _addSystemMessage(roomId, 'Image send failed: $e');
      notifyListeners();
    }
  }

  Future<void> sendAttachment({
    required String roomId,
    required String fileName,
    required String mimeType,
    required Uint8List bytes,
    String? localPreviewPath,
  }) async {
    if (_router == null) return;
    await _router!.sendFileOrVoiceMessage(
      roomId: roomId,
      fileName: fileName,
      mimeType: mimeType,
      bytes: bytes,
      localPreviewPath: localPreviewPath,
    );
    _schedulePersist();
  }

  Future<void> pickAndSendFile(String roomId) async {
    try {
      final payload = await _mediaQr.pickFile();
      if (payload == null || _router == null) return;
      await sendAttachment(
        roomId: roomId,
        fileName: payload.fileName,
        mimeType: payload.mimeType,
        bytes: payload.bytes,
        localPreviewPath: payload.path,
      );
    } catch (e) {
      _addSystemMessage(roomId, 'File send failed: $e');
      notifyListeners();
    }
  }

  Future<String> openAttachmentExternally(
    ChatMessage message, {
    bool allowExecutable = false,
  }) async {
    final path = message.attachmentPath;
    if (path == null || path.isEmpty) return 'NOT_FOUND';
    return _mediaQr.openFile(
      path: path,
      mimeType: message.mimeType,
      fileName: message.fileName,
      allowExecutable: allowExecutable,
    );
  }

  Future<String?> saveAttachmentToDevice(ChatMessage message) async {
    final path = message.attachmentPath;
    if (path == null || path.isEmpty) return null;
    return _mediaQr.saveToDownloads(
      path: path,
      mimeType: message.mimeType,
      fileName: message.fileName,
    );
  }

  Future<void> toggleVoiceRecording(String roomId) async {
    if (!_isRecordingVoice) {
      final granted = await _permissions.requestMicrophonePermission();
      if (!granted) {
        _addSystemMessage(roomId, 'Microphone permission denied.');
        notifyListeners();
        return;
      }
      final ok = await _mediaQr.startVoiceRecording();
      if (ok) {
        _isRecordingVoice = true;
        notifyListeners();
      }
      return;
    }

    _isRecordingVoice = false;
    notifyListeners();
    final recorded = await _mediaQr.stopVoiceRecording();
    if (recorded != null && _router != null) {
      await _router!.sendFileOrVoiceMessage(
        roomId: roomId,
        fileName: recorded.fileName,
        mimeType: recorded.mimeType,
        bytes: recorded.bytes,
        localPreviewPath: recorded.path,
      );
      _schedulePersist();
    }
  }

  Future<void> togglePlayAudio(String path) async {
    if (_playingAudioPath == path) {
      await _mediaQr.stopAudio();
      _playingAudioPath = null;
      notifyListeners();
      return;
    }
    final ok = await _mediaQr.playAudio(path);
    _playingAudioPath = ok ? path : null;
    notifyListeners();
  }

  Future<List<String>> closestRelaysForGeohash(String geohash) {
    return RelayDirectory.closestRelaysForGeohash(geohash, count: 5);
  }

  void setGlassTransparency(double value) {
    _glassTransparency = value.clamp(0.15, 1.0);
    notifyListeners();
  }

  Future<void> joinChannel(String rawName, {String? password}) async {
    final trimmed = rawName.trim().toLowerCase();
    if (trimmed.isEmpty) return;
    final room = trimmed.startsWith('#') ? trimmed : '#$trimmed';
    _ensureRoom(room);
    if (password != null && password.isNotEmpty && _router != null) {
      await _router!.setChannelPassword(room, password);
    }
    if (room.startsWith('#geo-')) {
      _nostrPool.subscribeGeohash(room.substring(5));
    }
    openChat(room);
  }

  void selectRoom(String roomId) {
    _ensureRoom(roomId);
    _ensureGeohashSubscribed(roomId);
    _activeRoomId = roomId;
    _unreadByRoom[roomId] = 0;
    notifyListeners();
  }

  Future<void> submitInput(String rawInput) async {
    final router = _router;
    if (router == null) return;

    final parsed = IrcCommandParser.parse(rawInput);
    switch (parsed) {
      case SendPlainTextCommand(:final text):
        await _sendToActiveRoom(text);
      case JoinChannelCommand(:final channel):
        _ensureRoom(channel);
        _activeRoomId = channel;
        _unreadByRoom[channel] = 0;
        _addSystemMessage(channel, 'Joined $channel over BLE mesh.');
        notifyListeners();
      case LeaveChannelCommand(:final channel):
        final target = channel ?? _activeRoomId;
        if (target == defaultRoomId) {
          _addSystemMessage(defaultRoomId, 'Cannot leave default room $defaultRoomId.');
        } else {
          if (target.startsWith('#geo-')) {
            _nostrPool.unsubscribeGeohash(target.substring(5));
          }
          _rooms.remove(target);
          _messagesByRoom.remove(target);
          _unreadByRoom.remove(target);
          _activeRoomId = defaultRoomId;
          _addSystemMessage(defaultRoomId, 'Left $target.');
        }
        notifyListeners();
      case DirectMessageCommand(:final target, :final text):
        final peer = _findPeerByQuery(target);
        if (peer == null) {
          _addSystemMessage(
            _activeRoomId,
            'No peer matching "$target". Use /who to list discovered peers.',
          );
        } else {
          final dmRoom = 'dm:${peer.peerIdHex}';
          _ensureRoom(dmRoom);
          _activeRoomId = dmRoom;
          await router.sendDirectMessage(peerIdHex: peer.peerIdHex, text: text);
        }
      case WhoCommand():
        if (_peers.isEmpty) {
          _addSystemMessage(
            _activeRoomId,
            'No peers discovered yet. Keep Bluetooth on nearby devices running SheChat.',
          );
        } else {
          final lines = _peers.map((p) {
            final link = p.isDirectBle ? 'BLE-direct' : 'mesh/nostr';
            final sec = p.noiseReady ? 'Noise-E2EE' : 'prekey/nostr';
            return '  • ${p.nickname} [${p.shortId}] ($link, $sec)';
          }).join('\n');
          _addSystemMessage(_activeRoomId, 'Known peers (${_peers.length}):\n$lines');
        }
      case NickCommand(:final nickname):
        _nickname = nickname;
        router.nickname = nickname;
        await router.broadcastAnnouncement();
        _addSystemMessage(_activeRoomId, 'Nickname updated to $nickname.');
        await _persistIfEveryday();
      case GeoCommand(:final geohash, :final latitude, :final longitude):
        final hash = geohash ??
            Geohash.encode(latitude!, longitude!, precision: 5);
        if (!Geohash.isValid(hash)) {
          _addSystemMessage(_activeRoomId, 'Invalid Geohash "$hash".');
        } else {
          final room = '#geo-$hash';
          _ensureRoom(room);
          _activeRoomId = room;
          _unreadByRoom[room] = 0;
          _nostrPool.subscribeGeohash(hash);
          _addSystemMessage(
            room,
            'Subscribed to Geohash room #$hash over Nostr ($_nostrRelayCount relays connected).',
          );
        }
      case ModeCommand(:final modeName):
        await setVaultMode(
          modeName == 'stealth' ? VaultMode.stealth : VaultMode.everyday,
        );
      case ClearCommand():
        _messagesByRoom[_activeRoomId]?.clear();
        _addSystemMessage(_activeRoomId, 'Cleared transcript.');
      case WipeCommand():
        await panicWipe();
      case PerfCommand():
        await _displayPerf.refreshDisplayInfo(requestPeak: true);
        final snap = _displayPerf.notifier.value;
        final modes = snap.supportedHz.map((h) => '${h.round()}Hz').join(', ');
        _addSystemMessage(
          _activeRoomId,
          'Display: active ${snap.activeHz.toStringAsFixed(1)}Hz | '
          'peak requested ${snap.maxSupportedHz.toStringAsFixed(1)}Hz '
          '(ceiling ${snap.targetCeilingHz.toInt()}Hz) | panel modes [$modes] | '
          'avg frame ${snap.avgFrameMs.toStringAsFixed(2)}ms '
          '(budget ${snap.frameBudgetMs.toStringAsFixed(2)}ms, '
          '${snap.measuredFrames} frames)',
        );
      case PowCommand(:final difficulty):
        setPowDifficulty(difficulty);
        _addSystemMessage(
          _activeRoomId,
          'NIP-13 Proof-of-Work set to $difficulty leading zero bits for Geohash events.',
        );
      case PayCommand(:final rawToken, :final amountSats, :final memo):
        if (rawToken != null) {
          await claimCashuToken(rawToken, roomId: _activeRoomId);
        } else if (amountSats != null) {
          await sendCashuPayment(
            amountSats: amountSats,
            roomId: _activeRoomId,
            memo: memo,
          );
        }
      case HelpCommand():
        _addSystemMessage(_activeRoomId, IrcCommandParser.helpText);
      case InvalidIrcCommand(:final error):
        _addSystemMessage(_activeRoomId, error);
    }
    notifyListeners();
  }

  Future<void> _sendToActiveRoom(String text) =>
      _sendToRoom(_activeRoomId, text);

  Future<void> _sendToRoom(String roomId, String text) async {
    final router = _router;
    if (router == null) return;
    if (roomId.startsWith('dm:')) {
      final peerIdHex = roomId.substring(3);
      if (!_peers.any((p) => p.peerIdHex == peerIdHex)) {
        _addSystemMessage(roomId, 'Peer keys unavailable; wait for announcement.');
        return;
      }
      await router.sendDirectMessage(peerIdHex: peerIdHex, text: text);
    } else {
      await router.sendChannelMessage(roomId: roomId, text: text);
    }
    _schedulePersist();
  }

  Future<void> setVaultMode(VaultMode mode) async {
    _vaultMode = mode;
    await _vault.setMode(mode);
    if (mode == VaultMode.stealth) {
      _addSystemMessage(
        _activeRoomId,
        'Stealth Mode enabled: persisted vault erased; operating strictly in RAM.',
      );
    } else {
      await _persistIfEveryday();
      _addSystemMessage(
        _activeRoomId,
        'Everyday Mode enabled: keys & history sealed with ChaCha20-Poly1305.',
      );
    }
    notifyListeners();
  }

  /// Immediate Panic Wipe: erases all persisted secrets, clears message/peer
  /// buffers, and resets to a fresh ephemeral cryptographic identity.
  Future<void> panicWipe() async {
    _saveDebounce?.cancel();
    if (_playingAudioPath != null) {
      unawaited(_mediaQr.stopAudio());
    }
    _isRecordingVoice = false;
    _playingAudioPath = null;
    _cashuWallet.wipe();
    await _vault.panicWipe();
    final mediaDirPath = _router?.attachmentsDirPath;
    if (mediaDirPath != null) {
      try {
        final dir = Directory(mediaDirPath);
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      } catch (_) {}
    }
    _messagesByRoom.clear();
    _unreadByRoom.clear();
    _rooms
      ..clear()
      ..add(defaultRoomId);
    _messagesByRoom[defaultRoomId] = <ChatMessage>[];
    _activeRoomId = defaultRoomId;
    _openChatRoomId = null;
    _activeTabIndex = 0;
    _onboardingComplete = false;
    _peers.clear();
    // Switch UI to wiped onboarding state immediately without waiting for relay reconnect.
    notifyListeners();

    final freshIdentity = await PeerIdentity.generate();
    final freshNick = 'anon-${freshIdentity.shortFingerprint.substring(0, 4).toLowerCase()}';
    _nickname = freshNick;

    if (_router != null) {
      await _router!.resetIdentity(
        freshIdentity,
        newNickname: freshNick,
        reconnectNostr: connectNostrOnStart,
      );
    }

    _addSystemMessage(
      defaultRoomId,
      'PANIC WIPE COMPLETE: previous keys, sessions, and transcripts obliterated. '
      'Fresh ephemeral identity: $freshNick (${freshIdentity.shortFingerprint}).',
    );
    notifyListeners();
  }

  Future<void> reconnectNostrRelays() async {
    final id = _router?.identity;
    if (id == null) return;
    await _nostrPool.connect(
      privateKeyHex: id.nostrPrivateKeyHex,
      publicKeyHex: id.nostrPublicKeyHex,
    );
  }

  void _mergeNostrThreadsForPeers(Iterable<MeshPeer> peersList) {
    for (final peer in peersList) {
      final legacyRoom = 'dm:nostr:${peer.nostrPublicKeyHex}';
      final legacyMsgs = _messagesByRoom.remove(legacyRoom);
      final legacyUnread = _unreadByRoom.remove(legacyRoom) ?? 0;
      if (legacyMsgs == null && !_rooms.contains(legacyRoom)) continue;

      final targetRoom = 'dm:${peer.peerIdHex}';
      _ensureRoom(targetRoom);
      _rooms.remove(legacyRoom);
      final targetList = _messagesByRoom[targetRoom]!;
      if (legacyMsgs != null) {
        for (final m in legacyMsgs) {
          if (!targetList.any((existing) => existing.id == m.id)) {
            targetList.add(
              ChatMessage(
                id: m.id,
                roomId: targetRoom,
                senderIdHex: peer.peerIdHex,
                senderNickname: m.isOutgoing ? m.senderNickname : peer.nickname,
                text: m.text,
                timestampMs: m.timestampMs,
                route: m.route,
                isOutgoing: m.isOutgoing,
                isSystem: m.isSystem,
                isEncrypted: m.isEncrypted,
                isDelivered: m.isDelivered,
              ),
            );
          }
        }
        targetList.sort((a, b) => a.timestampMs.compareTo(b.timestampMs));
      }
      if (legacyUnread > 0) {
        _unreadByRoom[targetRoom] = (_unreadByRoom[targetRoom] ?? 0) + legacyUnread;
      }
      if (_activeRoomId == legacyRoom) {
        _activeRoomId = targetRoom;
      }
      if (_openChatRoomId == legacyRoom) {
        _openChatRoomId = targetRoom;
      }
    }
  }

  String roomTitle(String roomId) {
    if (roomId.startsWith('dm:nostr:')) {
      final pubHex = roomId.substring(9);
      final peer = _peers.where((p) => p.nostrPublicKeyHex == pubHex).firstOrNull;
      if (peer != null) return '@${peer.nickname} (${peer.shortId})';
      final msgs = _messagesByRoom[roomId];
      final incoming = msgs?.where((m) => !m.isOutgoing && m.senderNickname.isNotEmpty).firstOrNull;
      if (incoming != null) return '@${incoming.senderNickname}';
      return '@${pubHex.substring(0, pubHex.length >= 8 ? 8 : pubHex.length)}';
    }
    if (roomId.startsWith('dm:')) {
      final idHex = roomId.substring(3);
      final peer = _peers.where((p) => p.peerIdHex == idHex).firstOrNull;
      if (peer != null) return '@${peer.nickname} (${peer.shortId})';
      return '@${idHex.substring(0, idHex.length >= 8 ? 8 : idHex.length)}';
    }
    return roomId;
  }

  MeshPeer? _findPeerByQuery(String query) {
    final q = query.trim().toLowerCase();
    for (final p in _peers) {
      if (p.nickname.toLowerCase() == q ||
          p.peerIdHex.toLowerCase() == q ||
          p.shortId.toLowerCase() == q) {
        return p;
      }
    }
    for (final p in _peers) {
      if (p.nickname.toLowerCase().startsWith(q) ||
          p.peerIdHex.toLowerCase().startsWith(q)) {
        return p;
      }
    }
    return null;
  }

  void _onDeliveryAck(String msgIdHex) {
    var changed = false;
    for (final list in _messagesByRoom.values) {
      for (var i = 0; i < list.length; i++) {
        final msg = list[i];
        if (msg.id == msgIdHex && msg.isOutgoing && !msg.isDelivered) {
          list[i] = msg.copyWith(isDelivered: true);
          changed = true;
        }
      }
    }
    if (changed) {
      _schedulePersist();
      notifyListeners();
    }
  }

  void _onRouterMessage(ChatMessage msg) {
    _ensureRoom(msg.roomId);
    final list = _messagesByRoom[msg.roomId]!;
    if (!list.any((m) => m.id == msg.id)) {
      list.add(msg);
      if (_autoDelete24h) {
        final cutoffMs = DateTime.now()
            .subtract(const Duration(hours: 24))
            .millisecondsSinceEpoch;
        list.removeWhere((m) => !m.isSystem && m.timestampMs < cutoffMs);
      }
      if (list.length > 300) {
        list.removeAt(0);
      }
      if ((_openChatRoomId != msg.roomId || !_isAppForeground) &&
          !msg.isOutgoing) {
        _unreadByRoom[msg.roomId] = (_unreadByRoom[msg.roomId] ?? 0) + 1;
      }
      _maybeNotifyIncomingMessage(msg);
      _schedulePersist();
      notifyListeners();
    }
  }

  void _maybeNotifyIncomingMessage(ChatMessage msg) {
    if (msg.isOutgoing || msg.isSystem) return;
    if (_isAppForeground && _openChatRoomId == msg.roomId) return;

    final isStealth = _vaultMode == VaultMode.stealth;
    final title = isStealth
        ? 'SheChat'
        : (msg.roomId.startsWith('dm:')
            ? '@${msg.senderNickname}'
            : '${msg.roomId} · ${msg.senderNickname}');
    final body = isStealth
        ? 'New encrypted message'
        : switch (msg.mediaKind) {
            ChatMediaKind.image => 'Photo: ${msg.fileName ?? 'image.jpg'}',
            ChatMediaKind.voice => 'Voice note received',
            ChatMediaKind.file => 'File: ${msg.fileName ?? 'document'}',
            ChatMediaKind.text => msg.text,
          };
    _dispatchedNotifications.add((title: title, body: body, roomId: msg.roomId));
    if (_dispatchedNotifications.length > 50) {
      _dispatchedNotifications.removeAt(0);
    }
    unawaited(
      _mediaQr.showMessageNotification(
        title: title,
        body: body,
        roomId: msg.roomId,
      ),
    );
  }

  void _addSystemMessage(String roomId, String text) {
    _ensureRoom(roomId);
    final now = DateTime.now().millisecondsSinceEpoch;
    _messagesByRoom[roomId]!.add(
      ChatMessage(
        id: 'sys-$now-${_messagesByRoom[roomId]!.length}',
        roomId: roomId,
        senderIdHex: 'system',
        senderNickname: 'system',
        text: text,
        timestampMs: now,
        route: DeliveryRoute.localSystem,
        isOutgoing: false,
        isSystem: true,
      ),
    );
  }

  void _ensureRoom(String roomId) {
    if (!_rooms.contains(roomId)) {
      _rooms.add(roomId);
    }
    _messagesByRoom.putIfAbsent(roomId, () => <ChatMessage>[]);
  }

  void _schedulePersist() {
    if (_vaultMode != VaultMode.everyday) return;
    _saveDebounce?.cancel();
    _saveDebounce = Timer(
      const Duration(milliseconds: 500),
      () => unawaited(_persistIfEveryday()),
    );
  }

  Future<void> _persistIfEveryday() async {
    if (_vaultMode != VaultMode.everyday || _router == null) return;
    final flatMessages = <Map<String, dynamic>>[];
    for (final entry in _messagesByRoom.entries) {
      for (final msg in entry.value.where((m) => !m.isSystem)) {
        flatMessages.add(msg.toJson());
      }
    }
    if (flatMessages.length > 400) {
      flatMessages.removeRange(0, flatMessages.length - 400);
    }
    await _vault.saveEverydayState(
      identity: _router!.identity,
      nickname: _nickname,
      messages: flatMessages,
      peers: _peers.map((p) => p.toJson()).toList(growable: false),
    );
    await _vault.writeAuxiliarySecret(
      _cashuVaultKey,
      _cashuWallet.exportVaultJson(),
    );
  }

  String debugIdentitySummary() {
    final id = _router?.identity;
    if (id == null) return 'Identity not initialized';
    return const JsonEncoder.withIndent('  ').convert(<String, dynamic>{
      'nickname': _nickname,
      'peerId': id.peerIdHex,
      'shortFingerprint': id.shortFingerprint,
      'ed25519Pub': id.ed25519PublicKeyHex,
      'x25519Pub': id.x25519PublicKeyHex,
      'nostrPub': id.nostrPublicKeyHex,
      'oneTimePrekey': id.oneTimePrekeyHex,
      'vaultMode': _vaultMode.name,
    });
  }

  @override
  void dispose() {
    _saveDebounce?.cancel();
    _msgSub?.cancel();
    _ackSub?.cancel();
    _secNoticeSub?.cancel();
    _peerSub?.cancel();
    _adapterSub?.cancel();
    _nostrCountSub?.cancel();
    _torSub?.cancel();
    _displayPerf.dispose();
    unawaited(_torController.dispose());
    _router?.dispose();
    super.dispose();
  }
}
