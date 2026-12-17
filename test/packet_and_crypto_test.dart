import 'dart:convert';
import 'dart:typed_data';

import 'package:shechat/core/ble/ble_chunker.dart';
import 'package:shechat/core/crypto/identity_keys.dart';
import 'package:shechat/core/crypto/local_vault.dart';
import 'package:shechat/core/crypto/noise_protocol.dart';
import 'package:shechat/core/protocol/packet_codec.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('MeshPacket codec and security bounds', () {
    test('roundtrips signed padded packet and preserves signature across TTL decrement', () async {
      final alice = await PeerIdentity.generate();
      final bob = await PeerIdentity.generate();
      final rawPayload = Uint8List.fromList(utf8.encode('hello encrypted mesh world'));

      final signed = await alice.signPacket(
        MeshPacket(
          type: PacketType.noiseEncrypted,
          ttl: 7,
          timestampMs: 1735000000123,
          senderId: alice.peerId,
          recipientId: bob.peerId,
          sourceRoute: <Uint8List>[alice.peerId, bob.peerId],
          payload: rawPayload,
          isPadded: true,
        ),
      );

      final wire = signed.encode();
      final decoded = MeshPacket.decode(wire);
      expect(decoded.type, PacketType.noiseEncrypted);
      expect(decoded.ttl, 7);
      expect(decoded.payload, rawPayload);
      expect(decoded.sourceRoute?.length, 2);
      expect(
        await PeerIdentity.verifyPacketSignature(
          decoded,
          Uint8List.fromList(alice.ed25519PublicKey.bytes),
        ),
        isTrue,
      );

      // Relay decrements TTL; Ed25519 signature MUST remain valid.
      final relayed = MeshPacket.decode(decoded.copyWith(ttl: 6).encode());
      expect(relayed.ttl, 6);
      expect(
        await PeerIdentity.verifyPacketSignature(
          relayed,
          Uint8List.fromList(alice.ed25519PublicKey.bytes),
        ),
        isTrue,
      );

      // Tampering bucket padding byte is rejected by decode()
      final tamperedPad = Uint8List.fromList(wire);
      tamperedPad[tamperedPad.length - 10] ^= 0x01;
      expect(
        () => MeshPacket.decode(tamperedPad),
        throwsA(isA<PacketFormatException>()),
      );

      // Tampering actual payload data byte decodes cleanly but invalidates Ed25519 signature.
      final tamperedData = Uint8List.fromList(wire);
      // Corrupt payload byte (just before trailing 64-byte signature in unpadded frame)
      final unpaddedLen = MeshPacket.unpadFromBucket(wire).length;
      tamperedData[unpaddedLen - 66] ^= 0x01;
      // Recompute PKCS#7 checksum? Only unpadded bytes changed, trailing pad bytes remain valid!
      final tamperedPkt = MeshPacket.decode(tamperedData);
      expect(
        await PeerIdentity.verifyPacketSignature(
          tamperedPkt,
          Uint8List.fromList(alice.ed25519PublicKey.bytes),
        ),
        isFalse,
      );
    });

    test('pads Noise frames with official PKCS#7 256/512/1024/2048 stride buckets', () {
      for (final size in <int>[100, 200, 480, 990, 2000]) {
        final target = MeshPacket.optimalBlockSize(size);
        final padded = MeshPacket.padToBucket(Uint8List(size), targetSize: target);
        expect(kPaddingStrideBuckets.contains(padded.length), isTrue);
        final unpadded = MeshPacket.unpadFromBucket(padded);
        expect(unpadded.length, size);
      }
    });

    test('rejects malformed, truncated, oversized, and trailing-junk packets', () async {
      final alice = await PeerIdentity.generate();
      final valid = (await alice.signPacket(
        MeshPacket(
          type: PacketType.publicChannel,
          ttl: 7,
          timestampMs: 1735000000000,
          senderId: alice.peerId,
          payload: Uint8List.fromList(utf8.encode('hi')),
        ),
      ))
          .encode();

      expect(() => MeshPacket.decode(Uint8List(0)), throwsA(isA<PacketFormatException>()));
      expect(() => MeshPacket.decode(Uint8List(10)), throwsA(isA<PacketFormatException>()));
      expect(
        () => MeshPacket.decode(Uint8List(kMaxPacketWireBytes + 1)),
        throwsA(isA<PacketFormatException>()),
      );

      // Wrong version
      final badVer = Uint8List.fromList(valid)..[0] = 99;
      expect(() => MeshPacket.decode(badVer), throwsA(isA<PacketFormatException>()));

      // Unknown reserved flags (offset 11 in official BinaryProtocol header)
      final badFlags = Uint8List.fromList(valid)..[11] = 0x80;
      expect(() => MeshPacket.decode(badFlags), throwsA(isA<PacketFormatException>()));

      // Trailing extra byte
      final extra = Uint8List(valid.length + 1)..setRange(0, valid.length, valid);
      expect(() => MeshPacket.decode(extra), throwsA(isA<PacketFormatException>()));

      // Truncated signature
      final truncated = Uint8List.sublistView(valid, 0, valid.length - 5);
      expect(() => MeshPacket.decode(truncated), throwsA(isA<PacketFormatException>()));
    });

    test('raw deflate compression preserves signature across relay and rejects zip bombs', () async {
      final alice = await PeerIdentity.generate();
      final bigRepeated = Uint8List.fromList(
        utf8.encode(List<String>.filled(40, 'shechat mesh network test ').join()),
      );
      final signed = await alice.signPacket(
        MeshPacket(
          type: PacketType.publicChannel,
          ttl: 7,
          timestampMs: 1735000000555,
          senderId: alice.peerId,
          recipientId: kBroadcastRecipientBytes,
          payload: bigRepeated,
        ),
      );
      final raw = signed.encode();
      expect(raw.length, lessThan(bigRepeated.length)); // actually compressed!
      final decoded = MeshPacket.decode(raw);
      expect(decoded.payload, bigRepeated);
      expect(
        await PeerIdentity.verifyPacketSignature(
          decoded,
          Uint8List.fromList(alice.ed25519PublicKey.bytes),
        ),
        isTrue,
      );

      // Crafted compression bomb declaring huge expanded size over small compressed payload
      final bomb = Uint8List.fromList(raw);
      // payloadLength stays small, overwrite 2-byte originalSize at offset 14 + 8 + 8 = 30
      ByteData.sublistView(bomb).setUint16(30, 65000, Endian.big);
      expect(() => MeshPacket.decode(bomb), throwsA(isA<PacketFormatException>()));
    });

    test('FragmentManager splits >512B packets and reassembles out of order', () async {
      final alice = await PeerIdentity.generate();
      final largeBytes = Uint8List.fromList(
        List<int>.generate(1400, (i) => (i * 73) & 0xFF), // incompressible binary
      );
      final signed = await alice.signPacket(
        MeshPacket(
          type: PacketType.fileTransfer,
          ttl: 7,
          timestampMs: 1735000001000,
          senderId: alice.peerId,
          recipientId: kBroadcastRecipientBytes,
          payload: largeBytes,
        ),
      );
      final frags = FragmentManager.createFragments(signed);
      expect(frags.length, greaterThan(2));
      for (final f in frags) {
        expect(f.type, PacketType.fragment);
        expect(f.encode().length, lessThanOrEqualTo(kFragmentSizeThreshold));
      }

      final reassembler = FragmentManager();
      MeshPacket? reassembled;
      for (final f in frags.reversed) {
        reassembled = reassembler.acceptFragment(f);
      }
      expect(reassembled, isNotNull);
      expect(reassembled!.payload, largeBytes);
      expect(
        await PeerIdentity.verifyPacketSignature(
          reassembled,
          Uint8List.fromList(alice.ed25519PublicKey.bytes),
        ),
        isTrue,
      );
    });

    test('PeerAnnouncement decodes stock Bitchat TLV and VerificationQrData + FilePacket validate safely', () async {
      final alice = await PeerIdentity.generate();
      // Construct minimal stock Bitchat TLV (0x01 nick, 0x02 noise, 0x03 sign ONLY)
      final nick = utf8.encode('stock-peer');
      final minimalTlv = BytesBuilder()
        ..addByte(0x01)
        ..addByte(nick.length)
        ..add(nick)
        ..addByte(0x02)
        ..addByte(32)
        ..add(alice.x25519PublicKey.bytes)
        ..addByte(0x03)
        ..addByte(32)
        ..add(alice.ed25519PublicKey.bytes);
      final decodedAnn = PeerAnnouncement.decode(minimalTlv.toBytes());
      expect(decodedAnn.nickname, 'stock-peer');
      expect(decodedAnn.x25519PublicKey, alice.x25519PublicKey.bytes);

      final qrUri = await VerificationQrData.buildSignedQrUri(
        identity: alice,
        nickname: 'alice',
      );
      expect(qrUri.startsWith('bitchat://verify?'), isTrue);
      final verifiedQr = await VerificationQrData.verifyScannedQr(qrUri);
      expect(verifiedQr, isNotNull);
      expect(verifiedQr!.nickname, 'alice');

      final dirtyFile = MeshFilePacket(
        fileName: '../../../etc/passwd',
        mimeType: 'text/plain',
        content: Uint8List.fromList(utf8.encode('safe payload')),
      );
      expect(dirtyFile.fileName.contains('..'), isFalse);
      expect(dirtyFile.fileName.contains('/'), isFalse);
      final decodedFile = MeshFilePacket.decode(dirtyFile.encode()!);
      expect(decodedFile?.content, utf8.encode('safe payload'));

      final chanCrypto = NoiseChannelEncryption();
      await chanCrypto.setChannelPassword('s3cr3t', '#ops');
      final cipher = await chanCrypto.encryptChannelMessage('hello ops', '#ops');
      expect(await chanCrypto.decryptChannelMessage(cipher, '#ops'), 'hello ops');
    });
  });

  group('Noise_XX and Noise_X cryptography', () {
    test('Noise_XX handshake completes, handles out-of-order packets, and blocks replay/tamper', () async {
      final alice = await PeerIdentity.generate();
      final bob = await PeerIdentity.generate();
      final emptyPrologue = Uint8List(0);

      final hsAlice = await NoiseXXHandshake.create(
        isInitiator: true,
        localStaticKeyPair: alice.x25519KeyPair,
        prologue: emptyPrologue,
      );
      final hsBob = await NoiseXXHandshake.create(
        isInitiator: false,
        localStaticKeyPair: bob.x25519KeyPair,
        prologue: emptyPrologue,
      );

      final (m1, sA1) = await hsAlice.writeMessage();
      expect(sA1, isNull);
      final (_, sB1) = await hsBob.readMessage(m1);
      expect(sB1, isNull);

      final (m2, sB2) = await hsBob.writeMessage();
      expect(sB2, isNull);
      final (_, sA2) = await hsAlice.readMessage(m2);
      expect(sA2, isNull);

      final (m3, aliceSession) = await hsAlice.writeMessage();
      expect(aliceSession, isNotNull);
      final (_, bobSession) = await hsBob.readMessage(m3);
      expect(bobSession, isNotNull);

      expect(aliceSession!.handshakeHash, bobSession!.handshakeHash);
      expect(aliceSession.remoteStaticPublicKey, bob.x25519PublicKey.bytes);
      expect(bobSession.remoteStaticPublicKey, alice.x25519PublicKey.bytes);

      final aad = Uint8List.fromList(<int>[...alice.peerId, ...bob.peerId]);
      final c0 = await aliceSession.sendCipher.encryptTransport(aad, utf8.encode('msg-0'));
      final c1 = await aliceSession.sendCipher.encryptTransport(aad, utf8.encode('msg-1'));
      final c2 = await aliceSession.sendCipher.encryptTransport(aad, utf8.encode('msg-2'));

      // Deliver out of order: 2, 0, 1
      expect(utf8.decode(await bobSession.receiveCipher.decryptTransport(aad, c2)), 'msg-2');
      expect(utf8.decode(await bobSession.receiveCipher.decryptTransport(aad, c0)), 'msg-0');
      expect(utf8.decode(await bobSession.receiveCipher.decryptTransport(aad, c1)), 'msg-1');

      // Replay must be rejected
      await expectLater(
        bobSession.receiveCipher.decryptTransport(aad, c1),
        throwsA(isA<NoiseProtocolException>()),
      );

      // Tampering tag must fail authentication
      final tampered = Uint8List.fromList(c0);
      tampered[tampered.length - 1] ^= 0xFF;
      await expectLater(
        bobSession.receiveCipher.decryptTransport(aad, tampered),
        throwsA(isA<NoiseProtocolException>()),
      );
    });

    test('Noise_X sealed box works with one-time prekey and rejects wrong recipient', () async {
      final alice = await PeerIdentity.generate();
      final bob = await PeerIdentity.generate();
      final eve = await PeerIdentity.generate();

      final sealed = await NoiseXSealedBox.seal(
        senderStaticKeyPair: alice.x25519KeyPair,
        recipientPublicKey: Uint8List.fromList(bob.oneTimePrekeyPublic.bytes),
        plaintext: utf8.encode('offline courier secret'),
        prologue: utf8.encode('shechat-courier-v2'),
      );

      final (plain, senderPub) = await NoiseXSealedBox.open(
        recipientKeyPair: bob.oneTimePrekeyPair,
        sealedBytes: sealed,
        prologue: utf8.encode('shechat-courier-v2'),
      );
      expect(utf8.decode(plain), 'offline courier secret');
      expect(senderPub, alice.x25519PublicKey.bytes);

      await expectLater(
        NoiseXSealedBox.open(
          recipientKeyPair: eve.x25519KeyPair,
          sealedBytes: sealed,
          prologue: utf8.encode('shechat-courier-v2'),
        ),
        throwsA(isA<NoiseProtocolException>()),
      );
    });
  });

  group('BLE chunker and LocalVault', () {
    test('chunks and reassembles 1500-byte payload out of order across small MTU', () {
      final payload = Uint8List.fromList(
        List<int>.generate(1500, (i) => (i * 31) & 0xFF),
      );
      final chunks = BleChunker.chunk(
        payload,
        frameId: 42,
        maxChunkPayloadBytes: 20,
      );
      expect(chunks.length, 75);

      final reassembler = BleChunkReassembler();
      Uint8List? result;
      for (final c in chunks.reversed) {
        result = reassembler.accept(c);
      }
      expect(result, payload);
    });

    test('LocalVault persists Everyday state, detects tampering, and wipes on Stealth/Panic', () async {
      final store = InMemorySecretStore();
      final vault = LocalVault(store: store);
      final id = await PeerIdentity.generate();

      await vault.saveEverydayState(
        identity: id,
        nickname: 'satoshi',
        messages: <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'm1',
            'roomId': '#mesh',
            'senderIdHex': id.peerIdHex,
            'senderNickname': 'satoshi',
            'text': 'sealed message',
            'timestampMs': 1735000000000,
            'route': 'bleMesh',
            'isOutgoing': true,
          },
        ],
        peers: const <Map<String, dynamic>>[],
      );

      final restored = await vault.loadEverydayState();
      expect(restored, isNotNull);
      expect(restored!.nickname, 'satoshi');
      expect(restored.identity.peerIdHex, id.peerIdHex);
      expect(restored.messages.length, 1);

      // Tampering encrypted vault envelope fails AEAD authentication cleanly
      final rawVaultJson =
          store.debugSnapshot['shechat_vault_sealed_state_v1']!;
      final idx = rawVaultJson.indexOf('"c":"') + 5;
      final flipped = rawVaultJson[idx] == 'A' ? 'B' : 'A';
      final tamperedEnv =
          '${rawVaultJson.substring(0, idx)}$flipped${rawVaultJson.substring(idx + 1)}';
      await store.write('shechat_vault_sealed_state_v1', tamperedEnv);
      expect(await vault.loadEverydayState(), isNull);

      // Switching to Stealth wipes persisted state
      await vault.setMode(VaultMode.stealth);
      expect(await vault.loadMode(), VaultMode.stealth);
      expect(await vault.loadEverydayState(), isNull);
      expect(store.debugSnapshot.containsKey('shechat_vault_sealed_state_v1'), isFalse);

      // Panic wipe clears all keys including mode
      await vault.panicWipe();
      expect(store.debugSnapshot, isEmpty);
    });
  });
}
