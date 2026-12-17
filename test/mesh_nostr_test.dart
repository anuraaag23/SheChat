import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:shechat/app/shechat_controller.dart';
import 'package:shechat/core/crypto/identity_keys.dart';
import 'package:shechat/core/crypto/local_vault.dart';
import 'package:shechat/core/mesh/irc_commands.dart';
import 'package:shechat/core/mesh/media_qr_bridge.dart';
import 'package:shechat/core/mesh/mesh_router.dart';
import 'package:shechat/core/mesh/mesh_transport.dart';
import 'package:shechat/core/nostr/geohash.dart';
import 'package:shechat/core/nostr/nip44.dart';
import 'package:shechat/core/nostr/nostr_client.dart';
import 'package:shechat/core/perf/display_perf.dart';
import 'package:shechat/core/protocol/packet_codec.dart';
import 'package:shechat/ui/liquid_glass/liquid_glass_physics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

class _InMemoryRelayHub {
  final List<_RelayClient> _clients = <_RelayClient>[];

  WebSocketChannel connectClient(Uri uri) {
    final c = _RelayClient(this);
    _clients.add(c);
    return c.channel;
  }

  void broadcastFrom(String frameJson) {
    final decoded = jsonDecode(frameJson);
    if (decoded is List && decoded.isNotEmpty && decoded[0] == 'EVENT') {
      final eventPayload = jsonEncode(<dynamic>['EVENT', 'sub', decoded[1]]);
      for (final client in List<_RelayClient>.from(_clients)) {
        client.pushToClient(eventPayload);
      }
    }
  }
}

class _RelayClient {
  _RelayClient(this.hub) {
    final clientSide = StreamController<dynamic>();
    final serverSide = StreamController<dynamic>();
    _toClient = clientSide;
    channel = _FakeWebSocketChannel(
      stream: clientSide.stream,
      sink: _RelaySink(serverSide.sink),
    );
    serverSide.stream.listen((dynamic data) {
      if (data is String) {
        hub.broadcastFrom(data);
      }
    });
  }

  final _InMemoryRelayHub hub;
  late final StreamController<dynamic> _toClient;
  late final WebSocketChannel channel;

  void pushToClient(String frame) {
    if (!_toClient.isClosed) {
      _toClient.add(frame);
    }
  }
}

class _RelaySink implements WebSocketSink {
  _RelaySink(this._inner);
  final StreamSink<dynamic> _inner;

  @override
  void add(dynamic data) => _inner.add(data);
  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _inner.addError(error, stackTrace);
  @override
  Future<dynamic> addStream(Stream<dynamic> stream) => _inner.addStream(stream);
  @override
  Future<dynamic> close([int? closeCode, String? closeReason]) => _inner.close();
  @override
  Future<dynamic> get done => _inner.done;
}

class _FakeWebSocketChannel implements WebSocketChannel {
  _FakeWebSocketChannel({required this.stream, required this.sink});

  @override
  final Stream<dynamic> stream;
  @override
  final WebSocketSink sink;
  @override
  int? get closeCode => null;
  @override
  String? get closeReason => null;
  @override
  String? get protocol => null;
  @override
  Future<void> get ready => Future<void>.value();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StubPerms implements PermissionRequester {
  @override
  Future<bool> hasBlePermissions() async => true;

  @override
  Future<bool> requestBlePermissions() async => true;

  @override
  Future<bool> requestCameraPermission() async => true;

  @override
  Future<bool> requestMicrophonePermission() async => true;

  @override
  Future<bool> requestNotificationPermission() async => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Multi-hop BLE Mesh, Noise E2EE, and Courier Store-and-Forward', () {
    test('relays #mesh messages and Noise_XX DMs across A <-> B <-> C with no direct A-C link', () async {
      final bus = InMemoryMeshBus();
      final tA = bus.createNode('ADDR-A');
      final tB = bus.createNode('ADDR-B');
      final tC = bus.createNode('ADDR-C');
      bus.connect('ADDR-A', 'ADDR-B');
      bus.connect('ADDR-B', 'ADDR-C');

      final idA = await PeerIdentity.generate();
      final idB = await PeerIdentity.generate();
      final idC = await PeerIdentity.generate();

      final rA = MeshRouter(
        identity: idA,
        nickname: 'alice',
        bleTransport: tA,
        enableRelayJitter: false,
      );
      final rB = MeshRouter(
        identity: idB,
        nickname: 'bob',
        bleTransport: tB,
        enableRelayJitter: false,
      );
      final rC = MeshRouter(
        identity: idC,
        nickname: 'carol',
        bleTransport: tC,
        enableRelayJitter: false,
      );

      final cMessages = <ChatMessage>[];
      final bMessages = <ChatMessage>[];
      final subC = rC.messages.listen(cMessages.add);
      final subB = rB.messages.listen(bMessages.add);

      await rA.start(connectNostr: false);
      await rB.start(connectNostr: false);
      await rC.start(connectNostr: false);
      await Future<void>.delayed(const Duration(milliseconds: 80));

      // Verify C discovered A across B
      expect(rC.peers.any((p) => p.peerIdHex == idA.peerIdHex), isTrue);

      // Public #mesh broadcast from A reaches C via B
      await rA.sendChannelMessage(roomId: '#mesh', text: 'mesh ping across relay');
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(
        cMessages.any((m) => m.roomId == '#mesh' && m.text == 'mesh ping across relay'),
        isTrue,
      );

      // Noise_XX E2EE DM from A to C across B (B must never decrypt it!)
      await rA.sendDirectMessage(
        peerIdHex: idC.peerIdHex,
        text: 'top secret multi-hop noise',
      );
      await Future<void>.delayed(const Duration(milliseconds: 160));

      expect(
        cMessages.any(
          (m) =>
              m.route == DeliveryRoute.noiseDirect &&
              m.isEncrypted &&
              m.text == 'top secret multi-hop noise',
        ),
        isTrue,
      );
      expect(
        bMessages.any((m) => m.text == 'top secret multi-hop noise'),
        isFalse,
      );

      await subC.cancel();
      await subB.cancel();
      await rA.dispose();
      await rB.dispose();
      await rC.dispose();
    });

    test('rejects spoofed PeerAnnouncement claiming another peerId', () async {
      final bus = InMemoryMeshBus();
      final tAttacker = bus.createNode('ADDR-ATK');
      final tVictim = bus.createNode('ADDR-VIC');
      bus.connect('ADDR-ATK', 'ADDR-VIC');

      final attacker = await PeerIdentity.generate();
      final victim = await PeerIdentity.generate();
      final realBob = await PeerIdentity.generate();

      final rVictim = MeshRouter(
        identity: victim,
        nickname: 'victim',
        bleTransport: tVictim,
        enableRelayJitter: false,
      );
      await rVictim.start(connectNostr: false);
      await tAttacker.start();

      // Attacker signs with attacker's key but puts Bob's peerId in senderId!
      final spoofedAnn = PeerAnnouncement(
        nickname: 'fake-bob',
        ed25519PublicKey: Uint8List.fromList(attacker.ed25519PublicKey.bytes),
        x25519PublicKey: Uint8List.fromList(attacker.x25519PublicKey.bytes),
        nostrPublicKeyHex: attacker.nostrPublicKeyHex,
      );
      final spoofedPkt = await attacker.signPacket(
        MeshPacket(
          type: PacketType.announce,
          ttl: 7,
          timestampMs: DateTime.now().millisecondsSinceEpoch,
          senderId: realBob.peerId, // mismatched!
          payload: spoofedAnn.encode(),
        ),
      );
      await tAttacker.broadcast(spoofedPkt.encode());
      await Future<void>.delayed(const Duration(milliseconds: 60));

      expect(rVictim.peers.any((p) => p.peerIdHex == realBob.peerIdHex), isFalse);
      expect(rVictim.peers.any((p) => p.nickname == 'fake-bob'), isFalse);
      await rVictim.dispose();
    });

    test('delivers offline DM via Noise_X store-and-forward moving courier', () async {
      final bus = InMemoryMeshBus();
      final tAlice = bus.createNode('ADDR-ALICE');
      final tCourier = bus.createNode('ADDR-COUR');
      final tCarol = bus.createNode('ADDR-CAROL');

      final alice = await PeerIdentity.generate();
      final courierId = await PeerIdentity.generate();
      final carol = await PeerIdentity.generate();

      final rAlice = MeshRouter(
        identity: alice,
        nickname: 'alice',
        bleTransport: tAlice,
        enableRelayJitter: false,
      );
      final rCourier = MeshRouter(
        identity: courierId,
        nickname: 'courier',
        bleTransport: tCourier,
        enableRelayJitter: false,
      );
      final rCarol = MeshRouter(
        identity: carol,
        nickname: 'carol',
        bleTransport: tCarol,
        enableRelayJitter: false,
      );

      final carolMessages = <ChatMessage>[];
      final subCarol = rCarol.messages.listen(carolMessages.add);

      // Alice knows Carol's keys from an earlier encounter, but Carol is currently disconnected.
      rAlice.seedKnownPeers(<MeshPeer>[
        MeshPeer(
          peerIdHex: carol.peerIdHex,
          nickname: 'carol',
          ed25519PublicKey: Uint8List.fromList(carol.ed25519PublicKey.bytes),
          x25519PublicKey: Uint8List.fromList(carol.x25519PublicKey.bytes),
          nostrPublicKeyHex: carol.nostrPublicKeyHex,
          oneTimePrekey: Uint8List.fromList(carol.oneTimePrekeyPublic.bytes),
        ),
      ]);

      await rAlice.start(connectNostr: false);
      await rCourier.start(connectNostr: false);

      // Step 1: Alice queues offline DM while completely isolated, then connects to courier.
      final sent = await rAlice.sendDirectMessage(
        peerIdHex: carol.peerIdHex,
        text: 'meet at north gate',
      );
      expect(sent.route, DeliveryRoute.courierStoreAndForward);
      expect(rAlice.courierStore.outboxEntries.length, 1);

      bus.connect('ADDR-ALICE', 'ADDR-COUR');
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(rCourier.courierStore.transitEntries.length, 1);

      // Step 2: Alice disconnects; courier walks into Carol's range.
      bus.disconnect('ADDR-ALICE', 'ADDR-COUR');
      await rCarol.start(connectNostr: false);
      bus.connect('ADDR-COUR', 'ADDR-CAROL');
      await Future<void>.delayed(const Duration(milliseconds: 120));

      expect(
        carolMessages.any(
          (m) =>
              m.route == DeliveryRoute.courierStoreAndForward &&
              m.isEncrypted &&
              m.text == 'meet at north gate',
        ),
        isTrue,
      );

      await subCarol.cancel();
      await rAlice.dispose();
      await rCourier.dispose();
      await rCarol.dispose();
    });
  });

  group('NIP-44 v2, NIP-59/17 Gift Wrap, Geohash, and IRC Commands', () {
    test('Geohash encodes, decodes bounds, and computes 8 neighbors', () {
      final hash = Geohash.encode(28.6139, 77.2090, precision: 5);
      expect(hash.length, 5);
      expect(Geohash.isValid(hash), isTrue);
      final bounds = Geohash.decodeBounds(hash);
      expect(28.6139 >= bounds.minLat && 28.6139 <= bounds.maxLat, isTrue);
      expect(77.2090 >= bounds.minLon && 77.2090 <= bounds.maxLon, isTrue);
      expect(Geohash.neighbors(hash).length, 8);
    });

    test('NIP-44 v2 padding boundaries and authenticated roundtrip', () async {
      expect(Nip44.calcPaddedLen(1), 32);
      expect(Nip44.calcPaddedLen(32), 32);
      expect(Nip44.calcPaddedLen(33), 64);
      expect(Nip44.calcPaddedLen(256), 256);
      expect(Nip44.calcPaddedLen(257), 320);

      final alice = await PeerIdentity.generate();
      final bob = await PeerIdentity.generate();

      final ckAB = await Nip44.getConversationKey(
        alice.nostrPrivateKeyHex,
        bob.nostrPublicKeyHex,
      );
      final ckBA = await Nip44.getConversationKey(
        bob.nostrPrivateKeyHex,
        alice.nostrPublicKeyHex,
      );
      expect(ckAB, ckBA);

      final sealed = await Nip44.encrypt('hello nostr nip44', ckAB);
      expect(await Nip44.decrypt(sealed, ckBA), 'hello nostr nip44');

      // Flip final base64 char to trigger MAC failure
      final tampered =
          '${sealed.substring(0, sealed.length - 2)}${sealed[sealed.length - 2] == 'A' ? 'B' : 'A'}=';
      await expectLater(
        Nip44.decrypt(tampered, ckBA),
        throwsA(isA<Nip44Exception>()),
      );
    });

    test('NIP-17/59 gift wrap hides sender key on outer wrapper and unwraps cleanly', () async {
      final alice = await PeerIdentity.generate();
      final bob = await PeerIdentity.generate();

      final wrap = await NostrGiftWrap.wrapDirectMessage(
        senderPrivateKeyHex: alice.nostrPrivateKeyHex,
        recipientPublicKeyHex: bob.nostrPublicKeyHex,
        message: 'private nostr fallback',
        senderNickname: 'alice',
      );
      expect(wrap.kind, 1059);
      expect(wrap.pubkey, isNot(alice.nostrPublicKeyHex));
      expect(wrap.verify(), isTrue);

      final unwrapped = await NostrGiftWrap.unwrapDirectMessage(
        recipientPrivateKeyHex: bob.nostrPrivateKeyHex,
        giftWrapEvent: wrap,
      );
      expect(unwrapped, isNotNull);
      expect(unwrapped!.senderPubkey, alice.nostrPublicKeyHex);
      expect(unwrapped.nickname, 'alice');
      expect(unwrapped.content, 'private nostr fallback');
    });

    test('IRC command parser parses commands and handles invalid usage safely', () {
      expect(IrcCommandParser.parse('/join ops'), isA<JoinChannelCommand>());
      expect(
        (IrcCommandParser.parse('/join ops') as JoinChannelCommand).channel,
        '#ops',
      );
      expect(
        IrcCommandParser.parse('/msg bob hello there'),
        isA<DirectMessageCommand>(),
      );
      expect(
        IrcCommandParser.parse('/geo 28.6139,77.2090'),
        isA<GeoCommand>(),
      );
      expect(IrcCommandParser.parse('/wipe'), isA<WipeCommand>());
      expect(IrcCommandParser.parse('/perf'), isA<PerfCommand>());
      expect(IrcCommandParser.parse('/unknown'), isA<InvalidIrcCommand>());
    });

    test('EulerSpring stays numerically stable and converges across 60..240Hz steps', () {
      for (final dt in <double>[1 / 60, 1 / 144, 1 / 165, 1 / 240]) {
        final s = EulerSpring(value: 0.0, stiffness: 1800, damping: 85);
        var settled = false;
        for (var i = 0; i < 300; i++) {
          settled = s.step(1.0, dt);
          expect(s.value.isFinite, isTrue);
          if (settled) break;
        }
        expect(settled, isTrue);
        expect(s.value, 1.0);
      }
    });

    test('password-locked channel encrypts payload and respects relayEnabled=false', () async {
      final bus = InMemoryMeshBus();
      final tA = bus.createNode('LK-A');
      final tB = bus.createNode('LK-B');
      final tC = bus.createNode('LK-C');
      bus.connect('LK-A', 'LK-B');
      bus.connect('LK-B', 'LK-C');

      final rA = MeshRouter(
        identity: await PeerIdentity.generate(),
        nickname: 'alice',
        bleTransport: tA,
        enableRelayJitter: false,
      );
      final rB = MeshRouter(
        identity: await PeerIdentity.generate(),
        nickname: 'bob',
        bleTransport: tB,
        enableRelayJitter: false,
      );
      final rC = MeshRouter(
        identity: await PeerIdentity.generate(),
        nickname: 'carol',
        bleTransport: tC,
        enableRelayJitter: false,
      );

      final bMsgs = <ChatMessage>[];
      final cMsgs = <ChatMessage>[];
      final subB = rB.messages.listen(bMsgs.add);
      final subC = rC.messages.listen(cMsgs.add);

      await rA.start(connectNostr: false);
      await rB.start(connectNostr: false);
      await rC.start(connectNostr: false);
      await rA.setChannelPassword('#trek-crew', 'summit-pass');
      await rC.setChannelPassword('#trek-crew', 'summit-pass');
      await Future<void>.delayed(const Duration(milliseconds: 80));

      // B has no password so B relays ciphertext without decrypting; C decrypts.
      await rA.sendChannelMessage(roomId: '#trek-crew', text: 'camp at ridge');
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(bMsgs.any((m) => m.text == 'camp at ridge'), isFalse);
      expect(
        cMsgs.any((m) => m.roomId == '#trek-crew' && m.isEncrypted && m.text == 'camp at ridge'),
        isTrue,
      );

      // Disabling relay on B prevents second message from reaching C.
      rB.relayEnabled = false;
      await rA.sendChannelMessage(roomId: '#trek-crew', text: 'do not forward');
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(cMsgs.any((m) => m.text == 'do not forward'), isFalse);

      await subB.cancel();
      await subC.cancel();
      await rA.dispose();
      await rB.dispose();
      await rC.dispose();
    });

    test('delivery receipts respect sendDeliveryReceipts and controller auto-delete purges >24h', () async {
      final bus = InMemoryMeshBus();
      final tA = bus.createNode('ACK-A');
      final tB = bus.createNode('ACK-B');
      bus.connect('ACK-A', 'ACK-B');

      final rA = MeshRouter(
        identity: await PeerIdentity.generate(),
        nickname: 'alice',
        bleTransport: tA,
        enableRelayJitter: false,
      );
      final rB = MeshRouter(
        identity: await PeerIdentity.generate(),
        nickname: 'bob',
        bleTransport: tB,
        enableRelayJitter: false,
      );

      final acks = <String>[];
      final ackSub = rA.deliveryAcks.listen(acks.add);

      await rA.start(connectNostr: false);
      await rB.start(connectNostr: false);
      await Future<void>.delayed(const Duration(milliseconds: 80));

      final msg1 = await rA.sendDirectMessage(
        peerIdHex: rB.identity.peerIdHex,
        text: 'receipt check 1',
      );
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(acks, contains(msg1.id));

      // Disable delivery receipts on B -> next DM should not ACK back to A.
      rB.sendDeliveryReceipts = false;
      final msg2 = await rA.sendDirectMessage(
        peerIdHex: rB.identity.peerIdHex,
        text: 'receipt suppressed',
      );
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(acks.contains(msg2.id), isFalse);

      await ackSub.cancel();
      await rA.dispose();
      await rB.dispose();

      // Controller auto-delete 24h test
      final now = DateTime.now();
      final store = InMemorySecretStore();
      final vault = LocalVault(store: store);
      final seededId = await PeerIdentity.generate();
      await vault.saveEverydayState(
        identity: seededId,
        nickname: 'tester',
        messages: <Map<String, dynamic>>[
          ChatMessage(
            id: 'old-msg',
            roomId: '#mesh',
            senderIdHex: seededId.peerIdHex,
            senderNickname: 'tester',
            text: 'expired msg',
            timestampMs:
                now.subtract(const Duration(hours: 25)).millisecondsSinceEpoch,
            route: DeliveryRoute.bleMesh,
            isOutgoing: true,
          ).toJson(),
          ChatMessage(
            id: 'recent-msg',
            roomId: '#mesh',
            senderIdHex: seededId.peerIdHex,
            senderNickname: 'tester',
            text: 'recent msg',
            timestampMs:
                now.subtract(const Duration(minutes: 10)).millisecondsSinceEpoch,
            route: DeliveryRoute.bleMesh,
            isOutgoing: true,
          ).toJson(),
        ],
        peers: const <Map<String, dynamic>>[],
      );
      final controller = SheChatController(
        vault: vault,
        bleTransport: InMemoryMeshBus().createNode('CTRL-NODE'),
        nostrPool: NostrRelayPool(relayUrls: const <String>[]),
        permissions: _StubPerms(),
        displayPerf: DisplayPerfMonitor(enablePlatformChannel: false),
        connectNostrOnStart: false,
      );
      await controller.initialize();
      expect(controller.messagesFor('#mesh').where((m) => !m.isSystem).length, 2);
      controller.setAutoDelete24h(true);
      expect(controller.messagesFor('#mesh').where((m) => !m.isSystem).length, 1);
      expect(
        controller.messagesFor('#mesh').any((m) => m.text == 'recent msg'),
        isTrue,
      );
      controller.dispose();
    });

    test('Bluetooth toggle off->on clears isDirectBle on off and recovers live RSSI/delivery on on', () async {
      final bus = InMemoryMeshBus();
      final tA = bus.createNode('BT-A');
      final tB = bus.createNode('BT-B');
      bus.connect('BT-A', 'BT-B', rssi: -52);

      final rA = MeshRouter(
        identity: await PeerIdentity.generate(),
        nickname: 'alice',
        bleTransport: tA,
        enableRelayJitter: false,
      );
      final rB = MeshRouter(
        identity: await PeerIdentity.generate(),
        nickname: 'bob',
        bleTransport: tB,
        enableRelayJitter: false,
      );

      final bMsgs = <ChatMessage>[];
      final subB = rB.messages.listen(bMsgs.add);
      await rA.start(connectNostr: false);
      await rB.start(connectNostr: false);
      await Future<void>.delayed(const Duration(milliseconds: 80));

      final peerBOnA = rA.peers.firstWhere((p) => p.peerIdHex == rB.identity.peerIdHex);
      expect(peerBOnA.isDirectBle, isTrue);
      expect(peerBOnA.rssi, anyOf(-52, -60));

      // Turn Bluetooth OFF on A
      await tA.stop();
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(rA.bleAdapterState, BleAdapterState.poweredOff);
      expect(
        rA.peers.firstWhere((p) => p.peerIdHex == rB.identity.peerIdHex).isDirectBle,
        isFalse,
      );

      // Turn Bluetooth back ON -> recovers direct link and exchanges messages
      await tA.start();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(rA.bleAdapterState, BleAdapterState.poweredOn);
      expect(
        rA.peers.firstWhere((p) => p.peerIdHex == rB.identity.peerIdHex).isDirectBle,
        isTrue,
      );

      await rA.sendChannelMessage(roomId: '#mesh', text: 'back after bt toggle');
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(bMsgs.any((m) => m.text == 'back after bt toggle'), isTrue);

      await subB.cancel();
      await rA.dispose();
      await rB.dispose();
    });

    test('merges legacy dm:nostr:<pubkey> thread into peer DM thread upon discovery', () async {
      final bus = InMemoryMeshBus();
      final tCtrl = bus.createNode('MERGE-CTRL');
      final tPeer = bus.createNode('MERGE-PEER');
      final peerIdentity = await PeerIdentity.generate();
      final rPeer = MeshRouter(
        identity: peerIdentity,
        nickname: 'diana',
        bleTransport: tPeer,
        enableRelayJitter: false,
      );

      final store = InMemorySecretStore();
      final vault = LocalVault(store: store);
      final localId = await PeerIdentity.generate();
      await vault.saveEverydayState(
        identity: localId,
        nickname: 'local',
        messages: <Map<String, dynamic>>[
          ChatMessage(
            id: 'nostr-early-1',
            roomId: 'dm:nostr:${peerIdentity.nostrPublicKeyHex}',
            senderIdHex: peerIdentity.nostrPublicKeyHex,
            senderNickname: 'diana',
            text: 'before ble discovery',
            timestampMs: DateTime.now().millisecondsSinceEpoch,
            route: DeliveryRoute.nostrRelay,
            isOutgoing: false,
          ).toJson(),
        ],
        peers: const <Map<String, dynamic>>[],
      );

      final controller = SheChatController(
        vault: vault,
        bleTransport: tCtrl,
        nostrPool: NostrRelayPool(relayUrls: const <String>[]),
        permissions: _StubPerms(),
        displayPerf: DisplayPerfMonitor(enablePlatformChannel: false),
        connectNostrOnStart: false,
      );
      await controller.initialize();
      expect(
        controller.rooms.contains('dm:nostr:${peerIdentity.nostrPublicKeyHex}'),
        isTrue,
      );

      // Now BLE discovers diana with the same Nostr public key.
      await rPeer.start(connectNostr: false);
      bus.connect('MERGE-CTRL', 'MERGE-PEER');
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(
        controller.rooms.contains('dm:nostr:${peerIdentity.nostrPublicKeyHex}'),
        isFalse,
      );
      final merged = controller.messagesFor('dm:${peerIdentity.peerIdHex}');
      expect(merged.any((m) => m.text == 'before ble discovery'), isTrue);

      await rPeer.dispose();
      controller.dispose();
    });

    test('handles fragmented file transfer, blocking, favorites, and 346-relay directory', () async {
      final bus = InMemoryMeshBus();
      final tA = bus.createNode('MEDIA-A');
      final tB = bus.createNode('MEDIA-B');
      bus.connect('MEDIA-A', 'MEDIA-B');

      final rA = MeshRouter(
        identity: await PeerIdentity.generate(),
        nickname: 'alice',
        bleTransport: tA,
        enableRelayJitter: false,
      );
      final rB = MeshRouter(
        identity: await PeerIdentity.generate(),
        nickname: 'bob',
        bleTransport: tB,
        enableRelayJitter: false,
      );

      final bMsgs = <ChatMessage>[];
      final subB = rB.messages.listen(bMsgs.add);
      await rA.start(connectNostr: false);
      await rB.start(connectNostr: false);
      await Future<void>.delayed(const Duration(milliseconds: 90));

      // Send a 1.3 KB incompressible file over fragmented Noise DM -> must arrive on B.
      final binaryPayload = Uint8List.fromList(
        List<int>.generate(1300, (i) => (i * 47 + 13) & 0xFF),
      );
      await rA.sendFileOrVoiceMessage(
        roomId: 'dm:${rB.identity.peerIdHex}',
        fileName: 'voice_note.m4a',
        mimeType: 'audio/mp4',
        bytes: binaryPayload,
      );
      await Future<void>.delayed(const Duration(milliseconds: 220));
      expect(
        bMsgs.any((m) => m.mediaKind == ChatMediaKind.voice && m.attachmentBytes == 1300),
        isTrue,
      );

      // Send a >200 KB incompressible photo (>450 fragments, exceeding old 256-fragment ceiling)
      final entropyRng = Random(42);
      final largePhotoPayload = Uint8List.fromList(
        List<int>.generate(220000, (_) => entropyRng.nextInt(256)),
      );
      final largeWireCheck = FragmentManager.createFragments(
        await rA.identity.signPacket(
          MeshPacket(
            type: PacketType.fileTransfer,
            ttl: 7,
            timestampMs: DateTime.now().millisecondsSinceEpoch,
            senderId: rA.identity.peerId,
            payload: largePhotoPayload,
          ),
        ),
      );
      expect(largeWireCheck.length, greaterThan(450));
      await rA.sendFileOrVoiceMessage(
        roomId: 'dm:${rB.identity.peerIdHex}',
        fileName: 'large_photo.jpg',
        mimeType: 'image/jpeg',
        bytes: largePhotoPayload,
      );
      await Future<void>.delayed(const Duration(milliseconds: 450));
      expect(
        bMsgs.any(
          (m) =>
              m.mediaKind == ChatMediaKind.image &&
              m.fileName == 'large_photo.jpg' &&
              m.attachmentBytes == 220000,
        ),
        isTrue,
      );

      // Favorite toggle propagates bidirectional state cleanly.
      await rA.togglePeerFavorite(rB.identity.peerIdHex);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(
        rB.peers.firstWhere((p) => p.peerIdHex == rA.identity.peerIdHex).theyFavoritedUs,
        isTrue,
      );

      // Blocking Alice suppresses further messages from Alice on Bob.
      rB.setPeerBlocked(rA.identity.peerIdHex, true);
      await rA.sendChannelMessage(roomId: '#mesh', text: 'blocked message');
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(bMsgs.any((m) => m.text == 'blocked message'), isFalse);

      // RelayDirectory parses bundled CSV & selects closest geographic relay.
      final entries = RelayDirectory.parseCsv(
        'Relay URL,Latitude,Longitude\n'
        'tokyo.example.com,35.6762,139.6503\n'
        'nyc.example.com,40.7128,-74.0060\n',
      );
      expect(entries.length, 2);
      expect(entries.first.url, 'wss://tokyo.example.com');

      // NostrEmbeddedWire roundtrip encoding inside NIP-17 DMs.
      final embeddedStr = NostrEmbeddedWire.encodePm(
        content: 'hello global mesh',
        messageId: 'm-123',
        recipientPeerIdHex: rB.identity.peerIdHex,
        senderPeerIdHex: rA.identity.peerIdHex,
      );
      expect(embeddedStr, isNotNull);
      expect(embeddedStr!.startsWith('bitchat1:'), isTrue);
      final decodedPm = NostrEmbeddedWire.decode(embeddedStr);
      expect(decodedPm, isNotNull);
      expect(decodedPm!.senderPeerIdHex, rA.identity.peerIdHex);
      expect(PrivateMessagePacket.decode(decodedPm.payload.data)?.content, 'hello global mesh');

      await subB.cancel();
      await rA.dispose();
      await rB.dispose();
    });

    test('transfers multi-chunk photos & files over Nostr DM + Geohash and dispatches notifications cleanly', () async {
      final relayHub = _InMemoryRelayHub();
      final poolA = NostrRelayPool(
        relayUrls: const <String>['wss://mock-relay.local'],
        socketFactory: relayHub.connectClient,
      );
      final poolB = NostrRelayPool(
        relayUrls: const <String>['wss://mock-relay.local'],
        socketFactory: relayHub.connectClient,
      );

      final bus = InMemoryMeshBus();
      final rA = MeshRouter(
        identity: await PeerIdentity.generate(),
        nickname: 'jaunpur-alice',
        bleTransport: bus.createNode('NOSTR-ONLY-A'),
        nostrPool: poolA,
        enableRelayJitter: false,
      );
      final rB = MeshRouter(
        identity: await PeerIdentity.generate(),
        nickname: 'lucknow-bob',
        bleTransport: bus.createNode('NOSTR-ONLY-B'),
        nostrPool: poolB,
        enableRelayJitter: false,
      );

      // Simulate previously discovered key on file while BLE links are out of range!
      rA.seedKnownPeers(<MeshPeer>[
        MeshPeer(
          peerIdHex: rB.identity.peerIdHex,
          nickname: 'lucknow-bob',
          ed25519PublicKey: Uint8List.fromList(rB.identity.ed25519PublicKey.bytes),
          x25519PublicKey: Uint8List.fromList(rB.identity.x25519PublicKey.bytes),
          nostrPublicKeyHex: rB.identity.nostrPublicKeyHex,
        ),
      ]);

      final bMsgs = <ChatMessage>[];
      final subB = rB.messages.listen(bMsgs.add);
      await rA.start(connectNostr: true);
      await rB.start(connectNostr: true);
      poolA.subscribeGeohash('tu');
      poolB.subscribeGeohash('tu');
      await Future<void>.delayed(const Duration(milliseconds: 60));

      // 1. Multi-chunk encrypted photo (~48 KB > 22 KB chunk limit) over NIP-17 Nostr DM
      final rng = Random(99);
      final nostrPhoto = Uint8List.fromList(
        List<int>.generate(48000, (_) => rng.nextInt(256)),
      );
      final sentDm = await rA.sendFileOrVoiceMessage(
        roomId: 'dm:${rB.identity.peerIdHex}',
        fileName: 'lucknow_pic.jpg',
        mimeType: 'image/jpeg',
        bytes: nostrPhoto,
      );
      expect(sentDm.route, DeliveryRoute.nostrRelay);
      for (var i = 0; i < 30; i++) {
        if (bMsgs.any(
          (m) =>
              m.route == DeliveryRoute.nostrRelay &&
              m.isEncrypted &&
              m.mediaKind == ChatMediaKind.image &&
              m.fileName == 'lucknow_pic.jpg' &&
              m.attachmentBytes == 48000,
        )) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(
        bMsgs.any(
          (m) =>
              m.route == DeliveryRoute.nostrRelay &&
              m.isEncrypted &&
              m.mediaKind == ChatMediaKind.image &&
              m.fileName == 'lucknow_pic.jpg' &&
              m.attachmentBytes == 48000,
        ),
        isTrue,
      );

      // 2. Document in public #geo-tu room over Nostr relay
      final sentGeo = await rA.sendFileOrVoiceMessage(
        roomId: '#geo-tu',
        fileName: 'travel_plan.txt',
        mimeType: 'text/plain',
        bytes: Uint8List.fromList(utf8.encode('Meetup at Hazratganj 6 PM')),
      );
      expect(sentGeo.route, DeliveryRoute.nostrRelay);
      for (var i = 0; i < 30; i++) {
        if (bMsgs.any(
          (m) =>
              m.roomId == '#geo-tu' &&
              m.route == DeliveryRoute.nostrRelay &&
              m.mediaKind == ChatMediaKind.file &&
              m.fileName == 'travel_plan.txt',
        )) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(
        bMsgs.any(
          (m) =>
              m.roomId == '#geo-tu' &&
              m.route == DeliveryRoute.nostrRelay &&
              m.mediaKind == ChatMediaKind.file &&
              m.fileName == 'travel_plan.txt',
        ),
        isTrue,
      );

      // 3. Notifications fire when backgrounded / other room, and redact in Stealth mode
      final ctrl = SheChatController(
        vault: LocalVault(store: InMemorySecretStore()),
        bleTransport: bus.createNode('NOTIF-CTRL'),
        nostrPool: NostrRelayPool(relayUrls: const <String>[]),
        mediaQrBridge: MediaQrBridge(enablePlatformChannel: false),
        permissions: _StubPerms(),
        displayPerf: DisplayPerfMonitor(enablePlatformChannel: false),
        connectNostrOnStart: false,
      );
      final tSender = bus.createNode('NOTIF-PEER');
      bus.connect('NOTIF-CTRL', 'NOTIF-PEER');
      final rSender = MeshRouter(
        identity: await PeerIdentity.generate(),
        nickname: 'sender',
        bleTransport: tSender,
        enableRelayJitter: false,
      );
      await ctrl.initialize();
      await rSender.start(connectNostr: false);
      await Future<void>.delayed(const Duration(milliseconds: 80));

      // Foreground + inside #mesh -> suppresses notification for #mesh
      ctrl.openChat('#mesh');
      ctrl.setAppForeground(true);
      await rSender.sendChannelMessage(roomId: '#mesh', text: 'visible on screen');
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(ctrl.dispatchedNotifications, isEmpty);

      // Backgrounded -> dispatches notification with sender/body
      ctrl.setAppForeground(false);
      await rSender.sendChannelMessage(roomId: '#mesh', text: 'ping while minimized');
      for (var i = 0; i < 20 && ctrl.dispatchedNotifications.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
      expect(ctrl.dispatchedNotifications.length, 1);
      expect(ctrl.dispatchedNotifications.last.body, 'ping while minimized');

      // Stealth mode -> redacts notification content
      await ctrl.setVaultMode(VaultMode.stealth);
      await rSender.sendChannelMessage(roomId: '#mesh', text: 'secret text');
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(ctrl.dispatchedNotifications.last.title, 'SheChat');
      expect(ctrl.dispatchedNotifications.last.body, 'New encrypted message');

      await subB.cancel();
      await rSender.dispose();
      await rA.dispose();
      await rB.dispose();
      ctrl.dispose();
    });

    test('handles >100:1 repetitive payloads without zip-bomb self-rejection and drops corrupted bitchat1 frames', () async {
      final relayHub = _InMemoryRelayHub();
      final poolA = NostrRelayPool(
        relayUrls: const <String>['wss://mock-relay.local'],
        socketFactory: relayHub.connectClient,
      );
      final poolB = NostrRelayPool(
        relayUrls: const <String>['wss://mock-relay.local'],
        socketFactory: relayHub.connectClient,
      );
      final idA = await PeerIdentity.generate();
      final idB = await PeerIdentity.generate();
      final got = <NostrIncomingMessage>[];
      final frag = FragmentManager();
      MeshFilePacket? decodedFile;
      final sub = poolB.messages.listen((msg) {
        got.add(msg);
        if (msg.embeddedFragmentPacket != null) {
          final full = frag.acceptFragment(msg.embeddedFragmentPacket!);
          if (full != null) {
            decodedFile = MeshFilePacket.decode(full.payload);
          }
        } else if (msg.embeddedFilePacketBytes != null) {
          decodedFile = MeshFilePacket.decode(msg.embeddedFilePacketBytes!);
        }
      });

      await poolA.connect(
        privateKeyHex: idA.nostrPrivateKeyHex,
        publicKeyHex: idA.nostrPublicKeyHex,
      );
      await poolB.connect(
        privateKeyHex: idB.nostrPrivateKeyHex,
        publicKeyHex: idB.nostrPublicKeyHex,
      );
      poolB.subscribeGeohash('tu89x');
      await Future<void>.delayed(const Duration(milliseconds: 50));

      // Highly repetitive 35 KB payload (>100:1 deflate ratio if compressed blindly)
      final repetitive = Uint8List.fromList(
        utf8.encode('SheChat repetitive log line 12345!\n' * 1000),
      );
      final encoded = MeshFilePacket(
        fileName: 'repetitive_log.txt',
        mimeType: 'text/plain',
        content: repetitive,
      ).encode()!;
      expect(
        await poolA.publishGeohashMedia(
          geohash: 'tu89x',
          filePacketBytes: encoded,
          senderPeerIdHex: idA.peerIdHex,
          nickname: 'sender',
        ),
        isTrue,
      );
      await Future<void>.delayed(const Duration(milliseconds: 220));
      expect(decodedFile?.fileName, 'repetitive_log.txt');
      expect(decodedFile?.content, equals(repetitive));

      // Corrupted bitchat1: frame over Geohash or NIP-17 must be dropped silently
      final beforeCount = got.length;
      final badGeoEvent = NostrEvent.createSigned(
        privateKeyHex: idA.nostrPrivateKeyHex,
        kind: 20000,
        tags: const <List<String>>[
          <String>['g', 'tu89x'],
          <String>['n', 'bad'],
        ],
        content: 'bitchat1:!!!invalid_base64!!!',
      );
      relayHub.broadcastFrom(jsonEncode(<dynamic>['EVENT', badGeoEvent.toJson()]));
      final badWrap = await NostrGiftWrap.wrapDirectMessage(
        senderPrivateKeyHex: idA.nostrPrivateKeyHex,
        recipientPublicKeyHex: idB.nostrPublicKeyHex,
        message: 'bitchat1:!!!invalid_dm_base64!!!',
        senderNickname: 'bad',
      );
      relayHub.broadcastFrom(jsonEncode(<dynamic>['EVENT', badWrap.toJson()]));
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(got.length, beforeCount);

      await sub.cancel();
      await poolA.dispose();
      await poolB.dispose();

      // Saved #geo-* rooms must auto-resubscribe on cold start restore
      final store = InMemorySecretStore();
      final bus = InMemoryMeshBus();
      final vault1 = LocalVault(store: store);
      final ctrl1 = SheChatController(
        vault: vault1,
        bleTransport: bus.createNode('GEO-RESTORE-1'),
        nostrPool: NostrRelayPool(
          relayUrls: const <String>['wss://mock-relay.local'],
          socketFactory: relayHub.connectClient,
        ),
        mediaQrBridge: MediaQrBridge(enablePlatformChannel: false),
        permissions: _StubPerms(),
        displayPerf: DisplayPerfMonitor(enablePlatformChannel: false),
        connectNostrOnStart: true,
      );
      await ctrl1.initialize();
      await ctrl1.completeOnboarding('alice-jaunpur');
      await ctrl1.joinChannel('#geo-tu89x');
      await ctrl1.submitInput('hi before restart');
      await Future<void>.delayed(const Duration(milliseconds: 550));
      ctrl1.dispose();

      final restoredPool = NostrRelayPool(
        relayUrls: const <String>['wss://mock-relay.local'],
        socketFactory: relayHub.connectClient,
      );
      final ctrl2 = SheChatController(
        vault: LocalVault(store: store),
        bleTransport: bus.createNode('GEO-RESTORE-2'),
        nostrPool: restoredPool,
        mediaQrBridge: MediaQrBridge(enablePlatformChannel: false),
        permissions: _StubPerms(),
        displayPerf: DisplayPerfMonitor(enablePlatformChannel: false),
        connectNostrOnStart: true,
      );
      await ctrl2.initialize();
      expect(restoredPool.activeGeohashes, contains('tu89x'));
      ctrl2.dispose();
    });
  });
}
