import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:shechat/app/shechat_controller.dart';
import 'package:shechat/core/cashu/cashu_wallet.dart';
import 'package:shechat/core/crypto/identity_keys.dart';
import 'package:shechat/core/crypto/local_vault.dart';
import 'package:shechat/core/mesh/irc_commands.dart';
import 'package:shechat/core/mesh/media_qr_bridge.dart';
import 'package:shechat/core/mesh/mesh_router.dart';
import 'package:shechat/core/mesh/mesh_transport.dart';
import 'package:shechat/core/nostr/blossom_client.dart';
import 'package:shechat/core/nostr/nip13_pow.dart';
import 'package:shechat/core/nostr/nostr_client.dart';
import 'package:shechat/core/nostr/tor_proxy.dart';
import 'package:shechat/core/perf/display_perf.dart';
import 'package:convert/convert.dart';
import 'package:crypto/crypto.dart' as dart_crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/export.dart' as pc;
import 'package:web_socket_channel/web_socket_channel.dart';

class _TestPerms implements PermissionRequester {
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

class _MockRelayHub {
  final List<StreamController<dynamic>> _clients = <StreamController<dynamic>>[];

  WebSocketChannel connectClient(Uri uri) {
    final outgoing = StreamController<dynamic>();
    final incoming = StreamController<dynamic>.broadcast();
    _clients.add(incoming);

    outgoing.stream.listen((dynamic raw) {
      if (raw is! String) return;
      final parsed = jsonDecode(raw) as List<dynamic>;
      if (parsed.isNotEmpty && parsed[0] == 'EVENT' && parsed.length >= 2) {
        final frame = jsonEncode(<dynamic>['EVENT', 'sub', parsed[1]]);
        for (final client in _clients) {
          if (!client.isClosed) client.add(frame);
        }
      }
    });

    return _FakeWebSocketChannel(incoming.stream, outgoing.sink);
  }
}

class _FakeWebSocketSink implements WebSocketSink {
  _FakeWebSocketSink(this._inner);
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
  _FakeWebSocketChannel(this.stream, StreamSink<dynamic> sink)
    : sink = _FakeWebSocketSink(sink);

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

void main() {
  group('Security & SSRF URL guards', () {
    test('RemoteUrlSecurity blocks loopback, link-local, RFC1918, and non-HTTPS URLs', () {
      expect(
        RemoteUrlSecurity.validateHttpsUrl('https://blossom.primal.net').host,
        'blossom.primal.net',
      );
      for (final bad in const <String>[
        'http://blossom.primal.net',
        'file:///etc/passwd',
        'https://user:pass@blossom.primal.net',
        'https://localhost/upload',
        'https://127.0.0.1:8080',
        'https://169.254.169.254/latest/meta-data/',
        'https://10.0.0.1/mint',
        'https://192.168.1.50/mint',
        'https://172.16.0.1/mint',
        'https://100.64.0.1/mint',
        'https://[::1]/mint',
      ]) {
        expect(
          () => RemoteUrlSecurity.validateHttpsUrl(bad),
          throwsFormatException,
          reason: 'Should reject SSRF/insecure URL: $bad',
        );
      }
    });
  });

  group('NIP-13 Proof-of-Work & spam filter', () {
    test('mines target difficulty bits and filters low-PoW incoming Geohash spam', () async {
      final senderId = await PeerIdentity.generate();
      final receiverId = await PeerIdentity.generate();

      final mined = await Nip13Pow.mineSignedEvent(
        privateKeyHex: senderId.nostrPrivateKeyHex,
        publicKeyHex: senderId.nostrPublicKeyHex,
        kind: 20000,
        baseTags: const <List<String>>[
          <String>['g', 'tdr1y'],
          <String>['n', 'alice'],
        ],
        content: 'hello world with PoW',
        targetDifficulty: 8,
      );
      expect(mined.verify(), isTrue);
      expect(Nip13Pow.countLeadingZeroBits(mined.id), greaterThanOrEqualTo(8));
      expect(Nip13Pow.meetsDifficulty(mined, 8), isTrue);
      expect(Nip13Pow.meetsDifficulty(mined, 20), isFalse);

      final relay = _MockRelayHub();
      final txPool = NostrRelayPool(
        relayUrls: const <String>['wss://mock.local'],
        socketFactory: relay.connectClient,
      )..powDifficulty = 8;
      final spamPool = NostrRelayPool(
        relayUrls: const <String>['wss://mock.local'],
        socketFactory: relay.connectClient,
      )..powDifficulty = 0;
      final rxPool = NostrRelayPool(
        relayUrls: const <String>['wss://mock.local'],
        socketFactory: relay.connectClient,
      )..minIncomingPowDifficulty = 8;

      final spammerId = await PeerIdentity.generate();
      await txPool.connect(
        privateKeyHex: senderId.nostrPrivateKeyHex,
        publicKeyHex: senderId.nostrPublicKeyHex,
      );
      await spamPool.connect(
        privateKeyHex: spammerId.nostrPrivateKeyHex,
        publicKeyHex: spammerId.nostrPublicKeyHex,
      );
      await rxPool.connect(
        privateKeyHex: receiverId.nostrPrivateKeyHex,
        publicKeyHex: receiverId.nostrPublicKeyHex,
      );
      rxPool.subscribeGeohash('tdr1y');

      final received = <NostrIncomingMessage>[];
      final sub = rxPool.messages.listen(received.add);

      await spamPool.publishGeohashMessage(
        geohash: 'tdr1y',
        text: 'zero-pow-spam',
        nickname: 'spammer',
      );
      await txPool.publishGeohashMessage(
        geohash: 'tdr1y',
        text: 'legit-pow-msg',
        nickname: 'alice',
      );
      await Future<void>.delayed(const Duration(milliseconds: 120));

      expect(received.length, 1);
      expect(received.single.text, 'legit-pow-msg');

      await sub.cancel();
      await txPool.dispose();
      await spamPool.dispose();
      await rxPool.dispose();
    });
  });

  group('Blossom BUD-01/BUD-02 encrypted uploads & tamper protection', () {
    test('uploads AES-GCM encrypted >256KB blob with signed 24242 auth and rejects tampered ciphertext', () async {
      final storedBlobs = <String, Uint8List>{};
      String? capturedAuthHeader;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((HttpRequest req) async {
        if (req.method == 'PUT' && req.uri.path == '/upload') {
          capturedAuthHeader = req.headers.value(HttpHeaders.authorizationHeader);
          final builder = BytesBuilder(copy: false);
          await for (final chunk in req) {
            builder.add(chunk);
          }
          final bytes = builder.takeBytes();
          final sha = hex.encode(dart_crypto.sha256.convert(bytes).bytes);
          storedBlobs[sha] = bytes;
          req.response.statusCode = 200;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode(<String, dynamic>{
            'url': 'http://127.0.0.1:${server.port}/$sha',
            'sha256': sha,
            'size': bytes.length,
          }));
          await req.response.close();
          return;
        }
        if (req.method == 'GET') {
          final hash = req.uri.path.replaceFirst('/', '');
          final data = storedBlobs[hash];
          if (data == null) {
            req.response.statusCode = 404;
            await req.response.close();
            return;
          }
          req.response.statusCode = 200;
          req.response.add(data);
          await req.response.close();
          return;
        }
        req.response.statusCode = 405;
        await req.response.close();
      });

      final client = BlossomClient(allowLocalhostForTest: true);
      final id = await PeerIdentity.generate();
      final payload = Uint8List.fromList(
        List<int>.generate(320 * 1024, (i) => (i * 13 + 7) & 0xff),
      );

      final descriptor = await client.uploadEncryptedBlob(
        serverUrl: 'http://127.0.0.1:${server.port}',
        nostrPrivateKeyHex: id.nostrPrivateKeyHex,
        plaintextBytes: payload,
        fileName: 'highres_photo.jpg',
        mimeType: 'image/jpeg',
      );

      expect(capturedAuthHeader, startsWith('Nostr '));
      final authJson = jsonDecode(
        utf8.decode(base64Decode(capturedAuthHeader!.substring(6))),
      ) as Map<String, dynamic>;
      final authEvent = NostrEvent.tryFromJson(authJson);
      expect(authEvent, isNotNull);
      expect(authEvent!.kind, 24242);
      expect(
        authEvent.tags.any((t) => t.length >= 2 && t[0] == 'x' && t[1] == descriptor.sha256Hex),
        isTrue,
      );

      // Server blob is AES-256-GCM ciphertext, not plaintext
      expect(storedBlobs[descriptor.sha256Hex], isNotNull);
      expect(storedBlobs[descriptor.sha256Hex], isNot(equals(payload)));

      // Wire encode -> decode -> download -> decrypt roundtrip
      final decodedWire = BlossomDescriptor.tryDecodeWire(descriptor.encodeWire());
      expect(decodedWire, isNotNull);
      final decrypted = await client.downloadAndDecrypt(decodedWire!);
      expect(decrypted, equals(payload));

      // Tamper 1 byte -> fails SHA-256 digest verification before decrypt
      storedBlobs[descriptor.sha256Hex]![10] ^= 0xff;
      await expectLater(
        () => client.downloadAndDecrypt(decodedWire),
        throwsFormatException,
      );

      // Enforce 10 MB hard cap
      final oversized = Uint8List(BlossomDescriptor.maxPlaintextBytes + 1);
      await expectLater(
        () => client.uploadEncryptedBlob(
          serverUrl: 'http://127.0.0.1:${server.port}',
          nostrPrivateKeyHex: id.nostrPrivateKeyHex,
          plaintextBytes: oversized,
          fileName: 'too_big.bin',
          mimeType: 'application/octet-stream',
        ),
        throwsFormatException,
      );

      // End-to-end MeshRouter >256 KB Geohash attachment over Nostr + Blossom
      final relayHub = _MockRelayHub();
      final bus = InMemoryMeshBus();
      final tempDirA = Directory.systemTemp.createTempSync('shechat_blossom_a_');
      final tempDirB = Directory.systemTemp.createTempSync('shechat_blossom_b_');
      addTearDown(() {
        if (tempDirA.existsSync()) tempDirA.deleteSync(recursive: true);
        if (tempDirB.existsSync()) tempDirB.deleteSync(recursive: true);
      });
      final poolA = NostrRelayPool(
        relayUrls: const <String>['wss://mock.local'],
        socketFactory: relayHub.connectClient,
      );
      final poolB = NostrRelayPool(
        relayUrls: const <String>['wss://mock.local'],
        socketFactory: relayHub.connectClient,
      );
      final routerA = MeshRouter(
        identity: id,
        nickname: 'alice',
        bleTransport: bus.createNode('BLOS-A'),
        nostrPool: poolA,
        blossomClient: client,
        attachmentsDirPath: tempDirA.path,
        enableRelayJitter: false,
      )..blossomServerUrl = 'http://127.0.0.1:${server.port}';
      final idB = await PeerIdentity.generate();
      final routerB = MeshRouter(
        identity: idB,
        nickname: 'bob',
        bleTransport: bus.createNode('BLOS-B'),
        nostrPool: poolB,
        blossomClient: client,
        attachmentsDirPath: tempDirB.path,
        enableRelayJitter: false,
      )..blossomServerUrl = 'http://127.0.0.1:${server.port}';

      await routerA.start(connectNostr: true);
      await routerB.start(connectNostr: true);
      poolA.subscribeGeohash('tdr1y');
      poolB.subscribeGeohash('tdr1y');
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final incomingB = <ChatMessage>[];
      final bSub = routerB.messages.listen(incomingB.add);
      await routerA.sendFileOrVoiceMessage(
        roomId: '#geo-tdr1y',
        fileName: 'panorama.jpg',
        mimeType: 'image/jpeg',
        bytes: payload,
      );
      await Future<void>.delayed(const Duration(milliseconds: 250));

      expect(incomingB.length, 1);
      final rx = incomingB.single;
      expect(rx.mediaKind, ChatMediaKind.image);
      expect(rx.isEncrypted, isTrue);
      expect(rx.attachmentBytes, payload.length);
      expect(File(rx.attachmentPath!).readAsBytesSync(), equals(payload));

      await bSub.cancel();
      await routerA.dispose();
      await routerB.dispose();
    });
  });

  group('Cashu eCash NUT-00/03 BDHKE & Panic Wipe', () {
    test('roundtrips cashuA/cashuB, swaps BDHKE proofs with mint, and wipes wallet', () async {
      final secp = pc.ECDomainParameters('secp256k1');
      final mintKeysPrivate = <int, BigInt>{
        1: BigInt.from(101),
        2: BigInt.from(202),
        4: BigInt.from(404),
        8: BigInt.from(808),
        16: BigInt.from(1616),
      };
      const keysetId = '009a1f293253e41e';

      final mintServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => mintServer.close(force: true));
      final mintBase = 'http://127.0.0.1:${mintServer.port}';

      mintServer.listen((HttpRequest req) async {
        req.response.headers.contentType = ContentType.json;
        if (req.method == 'GET' && req.uri.path == '/v1/keysets') {
          req.response.write(jsonEncode(<String, dynamic>{
            'keysets': <Map<String, dynamic>>[
              <String, dynamic>{'id': keysetId, 'unit': 'sat', 'active': true},
            ],
          }));
          await req.response.close();
          return;
        }
        if (req.method == 'GET' && req.uri.path == '/v1/keys/$keysetId') {
          final pubMap = <String, String>{};
          for (final e in mintKeysPrivate.entries) {
            pubMap[e.key.toString()] =
                hex.encode((secp.G * e.value)!.getEncoded(true));
          }
          req.response.write(jsonEncode(<String, dynamic>{
            'keysets': <Map<String, dynamic>>[
              <String, dynamic>{'id': keysetId, 'unit': 'sat', 'keys': pubMap},
            ],
          }));
          await req.response.close();
          return;
        }
        if (req.method == 'POST' && req.uri.path == '/v1/swap') {
          final bodyStr = await utf8.decoder.bind(req).join();
          final body = jsonDecode(bodyStr) as Map<String, dynamic>;
          final outputs = body['outputs'] as List<dynamic>;
          final sigs = <Map<String, dynamic>>[];
          for (final rawOut in outputs) {
            final outMap = rawOut as Map<String, dynamic>;
            final amt = (outMap['amount'] as num).toInt();
            final bPrimeHex = outMap['B_'] as String;
            final bPrime =
                secp.curve.decodePoint(Uint8List.fromList(hex.decode(bPrimeHex)))!;
            final priv = mintKeysPrivate[amt]!;
            final cPrime = (bPrime * priv)!;
            sigs.add(<String, dynamic>{
              'id': keysetId,
              'amount': amt,
              'C_': hex.encode(cPrime.getEncoded(true)),
            });
          }
          req.response.write(jsonEncode(<String, dynamic>{'signatures': sigs}));
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      // Mint initial 21 sats (16 + 4 + 1) authentically using k * Y
      final initialProofs = <CashuProof>[];
      for (final amt in const <int>[16, 4, 1]) {
        final secret = 'alice-secret-$amt';
        final y = CashuWallet.hashToCurve(utf8.encode(secret));
        final c = (y * mintKeysPrivate[amt]!)!;
        initialProofs.add(
          CashuProof(
            id: keysetId,
            amount: amt,
            secret: secret,
            cHex: hex.encode(c.getEncoded(true)),
            mintUrl: mintBase,
          ),
        );
      }

      final tokenV3 = CashuWallet.encodeCashuA(
        mintUrl: mintBase,
        proofs: initialProofs,
        memo: 'coffee',
      );
      final tokenV4 = CashuWallet.encodeCashuB(
        mintUrl: mintBase,
        proofs: initialProofs,
        memo: 'coffee',
      );
      expect(CashuWallet.tryDecodeToken(tokenV3)?.totalAmount, 21);
      expect(CashuWallet.tryDecodeToken(tokenV4)?.totalAmount, 21);
      expect(CashuWallet.tryDecodeToken(tokenV4)?.memo, 'coffee');

      final wallet = CashuWallet(allowLocalhostForTest: true);
      final store = InMemorySecretStore();
      final vault = LocalVault(store: store);
      final controller = SheChatController(
        vault: vault,
        bleTransport: InMemoryMeshBus().createNode('CASHU-CTRL'),
        nostrPool: NostrRelayPool(relayUrls: const <String>[]),
        mediaQrBridge: MediaQrBridge(enablePlatformChannel: false),
        permissions: _TestPerms(),
        displayPerf: DisplayPerfMonitor(enablePlatformChannel: false),
        cashuWallet: wallet,
        connectNostrOnStart: false,
      );
      await controller.initialize();
      await controller.completeOnboarding('bob');

      // Claim cashuB token via /pay command -> performs real BDHKE mint swap
      await controller.submitInput('/pay $tokenV4');
      expect(controller.cashuBalanceSats, 21);

      // Verify mathematical unblinded proof validity: C == k * hashToCurve(secret)
      for (final proof in wallet.proofs) {
        final expectedC = (CashuWallet.hashToCurve(utf8.encode(proof.secret)) *
            mintKeysPrivate[proof.amount]!)!;
        expect(proof.cHex, hex.encode(expectedC.getEncoded(true)));
      }

      // Duplicate claim rejected gracefully
      final dupRes = await controller.claimCashuToken(tokenV4);
      expect(dupRes.status, CashuClaimStatus.alreadyClaimed);
      expect(controller.cashuBalanceSats, 21);

      // Spend 13 sats offline/via split -> 8 sats remaining
      final sendOk = await controller.sendCashuPayment(
        amountSats: 13,
        roomId: '#mesh',
        memo: 'tip',
      );
      expect(sendOk, isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(controller.cashuBalanceSats, 8);
      final sentMsg = controller.messagesFor('#mesh').last;
      expect(
        CashuWallet.extractTokens(sentMsg.text).single.totalAmount,
        13,
        reason: 'Unexpected last message text: ${sentMsg.text}',
      );

      // Verify IRC commands /pow and /pay parsing
      expect(IrcCommandParser.parse('/pow 10'), isA<PowCommand>());
      await controller.submitInput('/pow 10');
      expect(controller.powDifficulty, 10);

      // Panic wipe destroys BOTH RAM Cashu proofs AND persisted vault Cashu store
      await controller.panicWipe();
      expect(controller.cashuBalanceSats, 0);
      expect(wallet.proofs, isEmpty);
      expect(await vault.readAuxiliarySecret('shechat_cashu_wallet_v1'), isNull);

      controller.dispose();
    });
  });

  group('Tor default non-blocking bootstrap & SOCKS5 detection', () {
    test('detects local SOCKS5 proxy port and never blocks initialize()', () async {
      final dummySocks = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => dummySocks.close());

      final tor = TorController();
      final status = await tor.enableTor(port: dummySocks.port);
      expect(status.isReady, isTrue);
      expect(status.socksPort, dummySocks.port);

      final client = await tor.createHttpClient();
      client.close(force: true);
      await tor.dispose();

      final relay = _MockRelayHub();
      final sw = Stopwatch()..start();
      final ctrl = SheChatController(
        vault: LocalVault(store: InMemorySecretStore()),
        bleTransport: InMemoryMeshBus().createNode('TOR-BOOT'),
        nostrPool: NostrRelayPool(
          relayUrls: const <String>['wss://mock.local'],
          socketFactory: relay.connectClient,
        ),
        mediaQrBridge: MediaQrBridge(enablePlatformChannel: false),
        permissions: _TestPerms(),
        displayPerf: DisplayPerfMonitor(enablePlatformChannel: false),
        connectNostrOnStart: true,
        connectTorOnStart: true,
      );
      await ctrl.initialize();
      sw.stop();
      expect(ctrl.initialized, isTrue);
      expect(sw.elapsedMilliseconds, lessThan(2000));
      ctrl.dispose();
    });
  });
}
