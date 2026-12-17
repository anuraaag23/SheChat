import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:bip340/bip340.dart' as bip340;
import 'package:convert/convert.dart';
import 'package:cryptography/cryptography.dart';
import 'package:pointycastle/ecc/api.dart';

import '../protocol/packet_codec.dart';

/// Cryptographic identities for a single local SheChat user.
///
/// - [ed25519KeyPair]: Signs mesh packets and peer announcements.
/// - [x25519KeyPair]: Static Noise keypair for mesh E2EE (`Noise_XX` / `Noise_X`).
/// - [nostrPrivateKeyHex]: 32-byte secp256k1 private key for Nostr (BIP-340 / NIP-44).
/// - [oneTimePrekeyPair]: Optional ephemeral X25519 prekey advertised for
///   forward-secret offline courier envelopes (`Noise_X`).
class PeerIdentity {
  PeerIdentity._({
    required this.ed25519KeyPair,
    required this.ed25519PublicKey,
    required this.x25519KeyPair,
    required this.x25519PublicKey,
    required this.nostrPrivateKeyHex,
    required this.nostrPublicKeyHex,
    required this.peerId,
    required this.oneTimePrekeyPair,
    required this.oneTimePrekeyPublic,
  });

  final SimpleKeyPair ed25519KeyPair;
  final SimplePublicKey ed25519PublicKey;
  final SimpleKeyPair x25519KeyPair;
  final SimplePublicKey x25519PublicKey;
  final String nostrPrivateKeyHex;
  final String nostrPublicKeyHex;
  final Uint8List peerId;
  SimpleKeyPair oneTimePrekeyPair;
  SimplePublicKey oneTimePrekeyPublic;

  String get peerIdHex => hex.encode(peerId);

  String get shortFingerprint => peerIdHex.substring(0, 8).toUpperCase();

  String get x25519PublicKeyHex => hex.encode(x25519PublicKey.bytes);

  String get ed25519PublicKeyHex => hex.encode(ed25519PublicKey.bytes);

  String get oneTimePrekeyHex => hex.encode(oneTimePrekeyPublic.bytes);

  static final Ed25519 _ed25519 = Ed25519();
  static final X25519 _x25519 = X25519();
  static final Sha256 _sha256 = Sha256();
  static final ECDomainParameters _secp256k1 = ECDomainParameters('secp256k1');

  /// Generates a brand-new local cryptographic identity using `Random.secure()`.
  static Future<PeerIdentity> generate() async {
    final edKeyPair = await _ed25519.newKeyPair();
    final edPub = await edKeyPair.extractPublicKey();

    final xKeyPair = await _x25519.newKeyPair();
    final xPub = await xKeyPair.extractPublicKey();

    final prekeyPair = await _x25519.newKeyPair();
    final prekeyPub = await prekeyPair.extractPublicKey();

    final nostrPriv = _generateSecp256k1PrivateKeyHex();
    final nostrPub = bip340.getPublicKey(nostrPriv);

    final peerId = await derivePeerId(Uint8List.fromList(xPub.bytes));

    return PeerIdentity._(
      ed25519KeyPair: edKeyPair,
      ed25519PublicKey: edPub,
      x25519KeyPair: xKeyPair,
      x25519PublicKey: xPub,
      nostrPrivateKeyHex: nostrPriv,
      nostrPublicKeyHex: nostrPub,
      peerId: peerId,
      oneTimePrekeyPair: prekeyPair,
      oneTimePrekeyPublic: prekeyPub,
    );
  }

  /// Restores an identity from raw 32-byte private key seeds.
  static Future<PeerIdentity> fromSeeds({
    required Uint8List ed25519Seed,
    required Uint8List x25519Seed,
    required String nostrPrivateKeyHex,
  }) async {
    if (ed25519Seed.length != 32 || x25519Seed.length != 32) {
      throw ArgumentError('Key seeds must be exactly 32 bytes');
    }
    if (!isValidSecp256k1PrivateKey(nostrPrivateKeyHex)) {
      throw ArgumentError('Invalid secp256k1 private key');
    }

    final edKeyPair = await _ed25519.newKeyPairFromSeed(ed25519Seed);
    final edPub = await edKeyPair.extractPublicKey();

    final xKeyPair = await _x25519.newKeyPairFromSeed(x25519Seed);
    final xPub = await xKeyPair.extractPublicKey();

    final prekeyPair = await _x25519.newKeyPair();
    final prekeyPub = await prekeyPair.extractPublicKey();

    final nostrPub = bip340.getPublicKey(nostrPrivateKeyHex.toLowerCase());
    final peerId = await derivePeerId(Uint8List.fromList(xPub.bytes));

    return PeerIdentity._(
      ed25519KeyPair: edKeyPair,
      ed25519PublicKey: edPub,
      x25519KeyPair: xKeyPair,
      x25519PublicKey: xPub,
      nostrPrivateKeyHex: nostrPrivateKeyHex.toLowerCase(),
      nostrPublicKeyHex: nostrPub,
      peerId: peerId,
      oneTimePrekeyPair: prekeyPair,
      oneTimePrekeyPublic: prekeyPub,
    );
  }

  Future<Map<String, String>> exportSecrets() async {
    final edBytes = await ed25519KeyPair.extractPrivateKeyBytes();
    final xBytes = await x25519KeyPair.extractPrivateKeyBytes();
    return <String, String>{
      'ed25519Seed': hex.encode(edBytes),
      'x25519Seed': hex.encode(xBytes),
      'nostrPriv': nostrPrivateKeyHex,
    };
  }

  Future<void> rotateOneTimePrekey() async {
    final nextPair = await _x25519.newKeyPair();
    final nextPub = await nextPair.extractPublicKey();
    oneTimePrekeyPair = nextPair;
    oneTimePrekeyPublic = nextPub;
  }

  static Future<Uint8List> derivePeerId(Uint8List x25519PublicBytes) async {
    final digest = await _sha256.hash(x25519PublicBytes);
    return Uint8List.fromList(digest.bytes.sublist(0, 8));
  }

  Future<MeshPacket> signPacket(MeshPacket packet) async {
    final sig = await _ed25519.sign(
      packet.signableBytes(),
      keyPair: ed25519KeyPair,
    );
    return packet.copyWith(signature: Uint8List.fromList(sig.bytes));
  }

  static Future<bool> verifyPacketSignature(
    MeshPacket packet,
    Uint8List ed25519PublicBytes,
  ) async {
    if (packet.signature == null || ed25519PublicBytes.length != 32) {
      return false;
    }
    return _ed25519.verify(
      packet.signableBytes(),
      signature: Signature(
        packet.signature!,
        publicKey: SimplePublicKey(ed25519PublicBytes, type: KeyPairType.ed25519),
      ),
    );
  }

  Future<Uint8List> signRawBytes(Uint8List data) async {
    final sig = await _ed25519.sign(data, keyPair: ed25519KeyPair);
    return Uint8List.fromList(sig.bytes);
  }

  static Future<bool> verifyRawSignature(
    Uint8List signatureBytes,
    Uint8List messageBytes,
    Uint8List ed25519PublicBytes,
  ) async {
    if (signatureBytes.length != 64 || ed25519PublicBytes.length != 32) {
      return false;
    }
    return _ed25519.verify(
      messageBytes,
      signature: Signature(
        signatureBytes,
        publicKey: SimplePublicKey(ed25519PublicBytes, type: KeyPairType.ed25519),
      ),
    );
  }

  /// NIP-19 `npub1...` Bech32 encoding of the 32-byte Nostr public key.
  String get npub => encodeNpub(nostrPublicKeyHex);

  static const String _bech32Charset = 'qpzry9x8gf2tvdw0s3jn54khce6mua7l';

  static String encodeNpub(String pubKeyHex) {
    final raw = Uint8List.fromList(hex.decode(pubKeyHex));
    if (raw.length != 32) return pubKeyHex;
    final words = _convertBits(raw, 8, 5, true);
    if (words == null) return pubKeyHex;
    final chk = _bech32Checksum('npub', words);
    final combined = <int>[...words, ...chk];
    return 'npub1${combined.map((w) => _bech32Charset[w]).join()}';
  }

  static String? decodeNpubToHex(String npubStr) {
    final lower = npubStr.trim().toLowerCase();
    if (!lower.startsWith('npub1') || lower.length < 12) return null;
    final dataPart = lower.substring(5);
    final values = <int>[];
    for (var i = 0; i < dataPart.length; i++) {
      final idx = _bech32Charset.indexOf(dataPart[i]);
      if (idx < 0) return null;
      values.add(idx);
    }
    if (values.length < 7) return null;
    if (_bech32Polymod(<int>[..._hrpExpand('npub'), ...values]) != 1) {
      return null;
    }
    final payload = _convertBits(values.sublist(0, values.length - 6), 5, 8, false);
    if (payload == null || payload.length != 32) return null;
    return hex.encode(payload);
  }

  static List<int> _hrpExpand(String hrp) {
    final out = <int>[];
    for (var i = 0; i < hrp.length; i++) {
      out.add(hrp.codeUnitAt(i) >> 5);
    }
    out.add(0);
    for (var i = 0; i < hrp.length; i++) {
      out.add(hrp.codeUnitAt(i) & 31);
    }
    return out;
  }

  static int _bech32Polymod(List<int> values) {
    const gen = <int>[0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3];
    var chk = 1;
    for (final v in values) {
      final top = chk >> 25;
      chk = ((chk & 0x1ffffff) << 5) ^ v;
      for (var i = 0; i < 5; i++) {
        if (((top >> i) & 1) != 0) chk ^= gen[i];
      }
    }
    return chk;
  }

  static List<int> _bech32Checksum(String hrp, List<int> data) {
    final values = <int>[..._hrpExpand(hrp), ...data, 0, 0, 0, 0, 0, 0];
    final mod = _bech32Polymod(values) ^ 1;
    return List<int>.generate(6, (i) => (mod >> (5 * (5 - i))) & 31);
  }

  static List<int>? _convertBits(List<int> data, int from, int to, bool pad) {
    var acc = 0;
    var bits = 0;
    final ret = <int>[];
    final maxv = (1 << to) - 1;
    for (final value in data) {
      if (value < 0 || (value >> from) != 0) return null;
      acc = (acc << from) | value;
      bits += from;
      while (bits >= to) {
        bits -= to;
        ret.add((acc >> bits) & maxv);
      }
    }
    if (pad && bits > 0) {
      ret.add((acc << (to - bits)) & maxv);
    } else if (bits >= from || ((acc << (to - bits)) & maxv) != 0) {
      return null;
    }
    return ret;
  }

  static bool isValidSecp256k1PrivateKey(String privHex) {
    if (privHex.length != 64) return false;
    final parsed = BigInt.tryParse(privHex, radix: 16);
    if (parsed == null) return false;
    return parsed >= BigInt.one && parsed < _secp256k1.n;
  }

  static String _generateSecp256k1PrivateKeyHex() {
    final rng = Random.secure();
    while (true) {
      final bytes = Uint8List.fromList(
        List<int>.generate(32, (_) => rng.nextInt(256)),
      );
      final candidate = hex.encode(bytes);
      if (isValidSecp256k1PrivateKey(candidate)) {
        return candidate;
      }
    }
  }
}

/// Wire-compatible `IdentityAnnouncement` TLV payload (`MessageType.ANNOUNCE = 0x01`)
/// with optional SheChat Nostr/Prekey TLVs (`0xE0`/`0xE1`) and `GossipTLV` (`0x04`).
class PeerAnnouncement {
  PeerAnnouncement({
    required this.nickname,
    required Uint8List ed25519PublicKey,
    required Uint8List x25519PublicKey,
    this.nostrPublicKeyHex = '',
    Uint8List? oneTimePrekey,
    List<Uint8List>? directNeighbors,
    this.capabilities = const <int>[0x01],
  }) : ed25519PublicKey = Uint8List.fromList(ed25519PublicKey),
       x25519PublicKey = Uint8List.fromList(x25519PublicKey),
       oneTimePrekey =
           oneTimePrekey == null ? null : Uint8List.fromList(oneTimePrekey),
       directNeighbors = directNeighbors
               ?.map((n) => Uint8List.fromList(n))
               .toList(growable: false) ??
           const <Uint8List>[];

  static const int tlvNickname = 0x01;
  static const int tlvNoisePublicKey = 0x02;
  static const int tlvSigningPublicKey = 0x03;
  static const int tlvDirectNeighbors = 0x04;
  static const int tlvCapabilities = 0x05;
  static const int tlvSheChatNostrPubKey = 0xE0;
  static const int tlvSheChatOneTimePrekey = 0xE1;

  final String nickname;
  final Uint8List ed25519PublicKey;
  final Uint8List x25519PublicKey;
  final String nostrPublicKeyHex;
  final Uint8List? oneTimePrekey;
  final List<Uint8List> directNeighbors;
  final List<int> capabilities;

  Uint8List encode() {
    final nickStr = nickname.trim().isEmpty ? 'anon' : nickname.trim();
    var nickBytes = utf8.encode(nickStr);
    if (nickBytes.length > 64) {
      nickBytes = nickBytes.sublist(0, 64);
    }
    if (ed25519PublicKey.length != 32 || x25519PublicKey.length != 32) {
      throw const PacketFormatException('Announcement keys must be 32 bytes each');
    }
    if (oneTimePrekey != null && oneTimePrekey!.length != 32) {
      throw const PacketFormatException('One-time prekey must be 32 bytes');
    }

    final builder = BytesBuilder(copy: false)
      ..addByte(tlvNickname)
      ..addByte(nickBytes.length)
      ..add(nickBytes)
      ..addByte(tlvNoisePublicKey)
      ..addByte(32)
      ..add(x25519PublicKey)
      ..addByte(tlvSigningPublicKey)
      ..addByte(32)
      ..add(ed25519PublicKey);

    if (capabilities.isNotEmpty && capabilities.length <= 255) {
      builder
        ..addByte(tlvCapabilities)
        ..addByte(capabilities.length)
        ..add(capabilities);
    }

    if (directNeighbors.isNotEmpty) {
      final capped = directNeighbors.take(10).toList(growable: false);
      builder
        ..addByte(tlvDirectNeighbors)
        ..addByte(capped.length * 8);
      for (final neighbor in capped) {
        if (neighbor.length == 8) {
          builder.add(neighbor);
        } else {
          final padded = Uint8List(8);
          final len = neighbor.length > 8 ? 8 : neighbor.length;
          padded.setRange(0, len, neighbor);
          builder.add(padded);
        }
      }
    }

    if (nostrPublicKeyHex.length == 64) {
      final nostrBytes = hex.decode(nostrPublicKeyHex);
      if (nostrBytes.length == 32) {
        builder
          ..addByte(tlvSheChatNostrPubKey)
          ..addByte(32)
          ..add(nostrBytes);
      }
    }

    if (oneTimePrekey != null) {
      builder
        ..addByte(tlvSheChatOneTimePrekey)
        ..addByte(32)
        ..add(oneTimePrekey!);
    }

    return builder.toBytes();
  }

  static PeerAnnouncement decode(Uint8List bytes) {
    if (bytes.length < 4) {
      throw const PacketFormatException('Truncated peer announcement');
    }
    var offset = 0;
    String? nickname;
    Uint8List? xPub;
    Uint8List? edPub;
    String nostrHex = '';
    Uint8List? prekey;
    final neighbors = <Uint8List>[];
    var caps = const <int>[];

    while (offset + 2 <= bytes.length) {
      final tlvType = bytes[offset++];
      final len = bytes[offset++];
      if (offset + len > bytes.length) {
        throw const PacketFormatException('Truncated TLV field in peer announcement');
      }
      final val = Uint8List.sublistView(bytes, offset, offset + len);
      offset += len;

      switch (tlvType) {
        case tlvNickname:
          nickname = utf8.decode(val, allowMalformed: true);
        case tlvNoisePublicKey:
          if (val.length != 32) {
            throw const PacketFormatException('Invalid noisePublicKey TLV length');
          }
          xPub = Uint8List.fromList(val);
        case tlvSigningPublicKey:
          if (val.length != 32) {
            throw const PacketFormatException('Invalid signingPublicKey TLV length');
          }
          edPub = Uint8List.fromList(val);
        case tlvDirectNeighbors:
          for (var p = 0; p + 8 <= val.length; p += 8) {
            neighbors.add(Uint8List.fromList(Uint8List.sublistView(val, p, p + 8)));
          }
        case tlvCapabilities:
          caps = List<int>.from(val);
        case tlvSheChatNostrPubKey:
          if (val.length == 32) {
            nostrHex = hex.encode(val);
          }
        case tlvSheChatOneTimePrekey:
          if (val.length == 32) {
            prekey = Uint8List.fromList(val);
          }
        default:
          // Forward-compatible: skip unknown TLVs cleanly.
          break;
      }
    }

    if (offset != bytes.length) {
      throw const PacketFormatException('Trailing partial TLV byte in announcement');
    }
    if (nickname == null || xPub == null || edPub == null) {
      throw const PacketFormatException(
        'IdentityAnnouncement missing mandatory nickname/noise/signing TLVs',
      );
    }

    return PeerAnnouncement(
      nickname: nickname,
      ed25519PublicKey: edPub,
      x25519PublicKey: xPub,
      nostrPublicKeyHex: nostrHex,
      oneTimePrekey: prekey,
      directNeighbors: neighbors,
      capabilities: caps,
    );
  }
}

/// Official `VerificationService` QR payload & Noise challenge/response codec.
class VerificationQrData {
  const VerificationQrData({
    required this.v,
    required this.noiseKeyHex,
    required this.signKeyHex,
    required this.nickname,
    required this.ts,
    required this.nonceB64,
    required this.sigHex,
    this.npub,
  });

  static const String context = 'bitchat-verify-v1';
  static const String responseContext = 'bitchat-verify-resp-v1';
  static const int maxQrAgeSeconds = 300;

  final int v;
  final String noiseKeyHex;
  final String signKeyHex;
  final String? npub;
  final String nickname;
  final int ts;
  final String nonceB64;
  final String sigHex;

  Uint8List canonicalBytes() {
    final builder = BytesBuilder(copy: false);
    void appendField(String value) {
      final data = utf8.encode(value);
      final len = data.length > 255 ? 255 : data.length;
      builder.addByte(len);
      builder.add(data.sublist(0, len));
    }

    appendField(context);
    appendField(v.toString());
    appendField(noiseKeyHex.toLowerCase());
    appendField(signKeyHex.toLowerCase());
    appendField(npub ?? '');
    appendField(nickname);
    appendField(ts.toString());
    appendField(nonceB64);
    return builder.toBytes();
  }

  String toUriString() {
    final params = <String, String>{
      'v': v.toString(),
      'noise': noiseKeyHex,
      'sign': signKeyHex,
      'nick': nickname,
      'ts': ts.toString(),
      'nonce': nonceB64,
      'sig': sigHex,
      if (npub != null && npub!.isNotEmpty) 'npub': npub!,
    };
    return Uri(scheme: 'bitchat', host: 'verify', queryParameters: params).toString();
  }

  static VerificationQrData? parseUri(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null ||
        (uri.scheme != 'bitchat' && uri.scheme != 'shechat') ||
        uri.host != 'verify') {
      return null;
    }
    final q = uri.queryParameters;
    final v = int.tryParse(q['v'] ?? '');
    final noise = q['noise'];
    final sign = q['sign'];
    final nick = q['nick'];
    final ts = int.tryParse(q['ts'] ?? '');
    final nonce = q['nonce'];
    final sig = q['sig'];
    if (v == null ||
        noise == null ||
        sign == null ||
        nick == null ||
        ts == null ||
        nonce == null ||
        sig == null) {
      return null;
    }
    return VerificationQrData(
      v: v,
      noiseKeyHex: noise.toLowerCase(),
      signKeyHex: sign.toLowerCase(),
      npub: q['npub'],
      nickname: nick,
      ts: ts,
      nonceB64: nonce,
      sigHex: sig.toLowerCase(),
    );
  }

  static Future<String> buildSignedQrUri({
    required PeerIdentity identity,
    required String nickname,
    DateTime? now,
  }) async {
    final rng = Random.secure();
    final nonce = Uint8List.fromList(List<int>.generate(16, (_) => rng.nextInt(256)));
    final nonceB64 = base64UrlEncode(nonce).replaceAll('=', '');
    final ts = ((now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000);
    final draft = VerificationQrData(
      v: 1,
      noiseKeyHex: identity.x25519PublicKeyHex,
      signKeyHex: identity.ed25519PublicKeyHex,
      npub: identity.npub,
      nickname: nickname,
      ts: ts,
      nonceB64: nonceB64,
      sigHex: '',
    );
    final sig = await identity.signRawBytes(draft.canonicalBytes());
    return VerificationQrData(
      v: draft.v,
      noiseKeyHex: draft.noiseKeyHex,
      signKeyHex: draft.signKeyHex,
      npub: draft.npub,
      nickname: draft.nickname,
      ts: draft.ts,
      nonceB64: draft.nonceB64,
      sigHex: hex.encode(sig),
    ).toUriString();
  }

  static Future<VerificationQrData?> verifyScannedQr(
    String rawUri, {
    int maxAgeSeconds = maxQrAgeSeconds,
    DateTime? now,
  }) async {
    final qr = parseUri(rawUri);
    if (qr == null) return null;
    final nowSec = (now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000;
    if ((nowSec - qr.ts).abs() > maxAgeSeconds) return null;
    try {
      final sigBytes = Uint8List.fromList(hex.decode(qr.sigHex));
      final signBytes = Uint8List.fromList(hex.decode(qr.signKeyHex));
      final ok = await PeerIdentity.verifyRawSignature(
        sigBytes,
        qr.canonicalBytes(),
        signBytes,
      );
      return ok ? qr : null;
    } catch (_) {
      return null;
    }
  }

  static Uint8List buildVerifyChallenge(String noiseKeyHex, Uint8List nonceA) {
    final noiseData = utf8.encode(noiseKeyHex);
    final nLen = min(noiseData.length, 255);
    final aLen = min(nonceA.length, 255);
    return (BytesBuilder(copy: false)
          ..addByte(0x01)
          ..addByte(nLen)
          ..add(noiseData.sublist(0, nLen))
          ..addByte(0x02)
          ..addByte(aLen)
          ..add(nonceA.sublist(0, aLen)))
        .toBytes();
  }

  static (String noiseKeyHex, Uint8List nonceA)? parseVerifyChallenge(
    Uint8List data,
  ) {
    var idx = 0;
    Uint8List? readTag(int expectedTag) {
      if (idx + 2 > data.length || data[idx] != expectedTag) return null;
      final len = data[idx + 1];
      idx += 2;
      if (idx + len > data.length) return null;
      final slice = Uint8List.sublistView(data, idx, idx + len);
      idx += len;
      return Uint8List.fromList(slice);
    }

    final noiseBytes = readTag(0x01);
    final nonce = readTag(0x02);
    if (noiseBytes == null || nonce == null) return null;
    return (utf8.decode(noiseBytes, allowMalformed: true), nonce);
  }

  static Future<Uint8List> buildVerifyResponse({
    required PeerIdentity identity,
    required String noiseKeyHex,
    required Uint8List nonceA,
  }) async {
    final noiseData = utf8.encode(noiseKeyHex);
    final nLen = min(noiseData.length, 255);
    final msg = (BytesBuilder(copy: false)
          ..add(utf8.encode(responseContext))
          ..addByte(nLen)
          ..add(noiseData.sublist(0, nLen))
          ..add(nonceA))
        .toBytes();
    final sig = await identity.signRawBytes(msg);
    final aLen = min(nonceA.length, 255);
    final sLen = min(sig.length, 255);
    return (BytesBuilder(copy: false)
          ..addByte(0x01)
          ..addByte(nLen)
          ..add(noiseData.sublist(0, nLen))
          ..addByte(0x02)
          ..addByte(aLen)
          ..add(nonceA.sublist(0, aLen))
          ..addByte(0x03)
          ..addByte(sLen)
          ..add(sig.sublist(0, sLen)))
        .toBytes();
  }

  static ({String noiseKeyHex, Uint8List nonceA, Uint8List signature})?
  parseVerifyResponse(Uint8List data) {
    var idx = 0;
    Uint8List? readTag(int expectedTag) {
      if (idx + 2 > data.length || data[idx] != expectedTag) return null;
      final len = data[idx + 1];
      idx += 2;
      if (idx + len > data.length) return null;
      final slice = Uint8List.sublistView(data, idx, idx + len);
      idx += len;
      return Uint8List.fromList(slice);
    }

    final noiseBytes = readTag(0x01);
    final nonce = readTag(0x02);
    final sig = readTag(0x03);
    if (noiseBytes == null || nonce == null || sig == null) return null;
    return (
      noiseKeyHex: utf8.decode(noiseBytes, allowMalformed: true),
      nonceA: nonce,
      signature: sig,
    );
  }

  static Future<bool> verifyResponseSignature({
    required String noiseKeyHex,
    required Uint8List nonceA,
    required Uint8List signature,
    required String signerPublicKeyHex,
  }) async {
    final noiseData = utf8.encode(noiseKeyHex);
    final nLen = min(noiseData.length, 255);
    final msg = (BytesBuilder(copy: false)
          ..add(utf8.encode(responseContext))
          ..addByte(nLen)
          ..add(noiseData.sublist(0, nLen))
          ..add(nonceA))
        .toBytes();
    try {
      final signBytes = Uint8List.fromList(hex.decode(signerPublicKeyHex));
      return await PeerIdentity.verifyRawSignature(signature, msg, signBytes);
    } catch (_) {
      return false;
    }
  }
}
