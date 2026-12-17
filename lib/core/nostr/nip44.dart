import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:convert/convert.dart';
import 'package:cryptography/cryptography.dart';
import 'package:pointycastle/api.dart' show KeyParameter, ParametersWithIV;
import 'package:pointycastle/ecc/api.dart';
import 'package:pointycastle/stream/chacha7539.dart';

class Nip44Exception implements Exception {
  const Nip44Exception(this.message);
  final String message;

  @override
  String toString() => 'Nip44Exception: $message';
}

/// Pure-Dart specification-compliant implementation of Nostr NIP-44 v2 encryption.
///
/// Pipeline:
/// 1. secp256k1 ECDH shared X-coordinate (`02 || recipientXOnlyPub` * senderPriv)
/// 2. HKDF-SHA256 Extract (`salt = "nip44-v2"`) -> `conversation_key` (32B)
/// 3. HKDF-SHA256 Expand (`info = nonce(32B)`, len = 76) -> `chacha_key(32)` +
///    `chacha_nonce(12)` + `hmac_key(32)`
/// 4. NIP-44 power-of-two padding (`[u16 len | utf8 | zeros]`)
/// 5. RFC 8439 ChaCha20 (`ChaCha7539Engine`) + HMAC-SHA256(`nonce || ciphertext`)
abstract final class Nip44 {
  static const int version = 2;
  static const int minPlaintextSize = 1;
  static const int maxPlaintextSize = 65535;

  static final ECDomainParameters _secp256k1 = ECDomainParameters('secp256k1');
  static final BigInt _curveP = BigInt.parse(
    'FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F',
    radix: 16,
  );
  static final Hmac _hmacSha256 = Hmac.sha256();
  static final List<int> _nip44Salt = utf8.encode('nip44-v2');

  /// Computes the 32-byte symmetric NIP-44 v2 conversation key between
  /// [senderPrivateKeyHex] and x-only [recipientPublicKeyHex].
  static Future<Uint8List> getConversationKey(
    String senderPrivateKeyHex,
    String recipientPublicKeyHex,
  ) async {
    final priv = BigInt.tryParse(senderPrivateKeyHex, radix: 16);
    if (priv == null || priv < BigInt.one || priv >= _secp256k1.n) {
      throw const Nip44Exception('Invalid secp256k1 private key');
    }
    final point = _liftX(recipientPublicKeyHex);
    final shared = (point * priv)!;
    if (shared.isInfinity || shared.x == null) {
      throw const Nip44Exception('Invalid ECDH shared point');
    }
    final sharedX = _bigTo32Bytes(shared.x!.toBigInteger()!);

    // HKDF-Extract(salt = "nip44-v2", IKM = sharedX) == HMAC-SHA256(salt, sharedX)
    final mac = await _hmacSha256.calculateMac(
      sharedX,
      secretKey: SecretKeyData(_nip44Salt),
    );
    return Uint8List.fromList(mac.bytes);
  }

  /// Expands [conversationKey] and 32-byte [nonce] into `(chachaKey, chachaNonce, hmacKey)`.
  static Future<({Uint8List chachaKey, Uint8List chachaNonce, Uint8List hmacKey})>
      getMessageKeys(Uint8List conversationKey, Uint8List nonce) async {
    if (conversationKey.length != 32) {
      throw const Nip44Exception('conversationKey must be 32 bytes');
    }
    if (nonce.length != 32) {
      throw const Nip44Exception('nonce must be 32 bytes');
    }
    final hkdf = Hkdf(hmac: _hmacSha256, outputLength: 76);
    // Use deriveKey with PRK directly via manual HKDF-Expand since cryptography.Hkdf
    // performs Extract+Expand when given secretKey+nonce. Implementing RFC 5869 Expand
    // directly ensures exact NIP-44 byte alignment!
    final prk = SecretKeyData(conversationKey);
    final t1 = Uint8List.fromList(
      (await _hmacSha256.calculateMac(<int>[...nonce, 0x01], secretKey: prk)).bytes,
    );
    final t2 = Uint8List.fromList(
      (await _hmacSha256.calculateMac(<int>[...t1, ...nonce, 0x02], secretKey: prk)).bytes,
    );
    final t3 = Uint8List.fromList(
      (await _hmacSha256.calculateMac(<int>[...t2, ...nonce, 0x03], secretKey: prk)).bytes,
    );
    // Keep unused reference silenced cleanly; Hkdf above isn't needed with direct Expand.
    assert(hkdf.outputLength == 76);

    final okm = Uint8List(76)
      ..setRange(0, 32, t1)
      ..setRange(32, 64, t2)
      ..setRange(64, 76, t3.sublist(0, 12));

    return (
      chachaKey: Uint8List.sublistView(okm, 0, 32),
      chachaNonce: Uint8List.sublistView(okm, 32, 44),
      hmacKey: Uint8List.sublistView(okm, 44, 76),
    );
  }

  static int calcPaddedLen(int unpaddedLen) {
    if (unpaddedLen < minPlaintextSize || unpaddedLen > maxPlaintextSize) {
      throw Nip44Exception('Plaintext length out of range: $unpaddedLen');
    }
    if (unpaddedLen <= 32) return 32;
    final nextPower = 1 << (unpaddedLen - 1).bitLength;
    final chunk = nextPower <= 256 ? 32 : nextPower ~/ 8;
    return chunk * (((unpaddedLen - 1) ~/ chunk) + 1);
  }

  static Uint8List pad(String plaintext) {
    final unpadded = Uint8List.fromList(utf8.encode(plaintext));
    final len = unpadded.length;
    if (len < minPlaintextSize || len > maxPlaintextSize) {
      throw Nip44Exception('Invalid plaintext byte length: $len');
    }
    final paddedLen = calcPaddedLen(len);
    final out = Uint8List(2 + paddedLen);
    ByteData.sublistView(out).setUint16(0, len, Endian.big);
    out.setRange(2, 2 + len, unpadded);
    return out;
  }

  static String unpad(Uint8List padded) {
    if (padded.length < 2 + 32) {
      throw const Nip44Exception('Truncated NIP-44 padded buffer');
    }
    final unpaddedLen = ByteData.sublistView(padded).getUint16(0, Endian.big);
    if (unpaddedLen < minPlaintextSize || unpaddedLen > maxPlaintextSize) {
      throw Nip44Exception('Invalid unpadded length: $unpaddedLen');
    }
    final expectedLen = 2 + calcPaddedLen(unpaddedLen);
    if (padded.length != expectedLen || 2 + unpaddedLen > padded.length) {
      throw const Nip44Exception('NIP-44 padding length mismatch');
    }
    for (var i = 2 + unpaddedLen; i < padded.length; i++) {
      if (padded[i] != 0) {
        throw const Nip44Exception('Non-zero NIP-44 padding byte');
      }
    }
    return utf8.decode(Uint8List.sublistView(padded, 2, 2 + unpaddedLen));
  }

  static Future<String> encrypt(
    String plaintext,
    Uint8List conversationKey, {
    Uint8List? nonce,
  }) async {
    final usedNonce = nonce ?? _random32Bytes();
    if (usedNonce.length != 32) {
      throw const Nip44Exception('Nonce must be 32 bytes');
    }
    final keys = await getMessageKeys(conversationKey, usedNonce);
    final padded = pad(plaintext);
    final ciphertext = _chacha20Process(keys.chachaKey, keys.chachaNonce, padded);

    final macInput = Uint8List(usedNonce.length + ciphertext.length)
      ..setRange(0, usedNonce.length, usedNonce)
      ..setRange(usedNonce.length, usedNonce.length + ciphertext.length, ciphertext);
    final mac = Uint8List.fromList(
      (await _hmacSha256.calculateMac(macInput, secretKey: SecretKeyData(keys.hmacKey))).bytes,
    );

    final payload = Uint8List(1 + 32 + ciphertext.length + 32)
      ..[0] = version
      ..setRange(1, 33, usedNonce)
      ..setRange(33, 33 + ciphertext.length, ciphertext)
      ..setRange(33 + ciphertext.length, 65 + ciphertext.length, mac);
    return base64Encode(payload);
  }

  static Future<String> decrypt(
    String payloadBase64,
    Uint8List conversationKey,
  ) async {
    if (payloadBase64.isEmpty || payloadBase64.startsWith('#')) {
      throw const Nip44Exception('Unsupported or empty NIP-44 payload');
    }
    if (payloadBase64.length < 132 || payloadBase64.length > 87472) {
      throw const Nip44Exception('Invalid NIP-44 base64 payload length');
    }
    final raw = base64Decode(payloadBase64);
    if (raw.length < 99 || raw.length > 65603) {
      throw const Nip44Exception('Invalid NIP-44 raw payload length');
    }
    if (raw[0] != version) {
      throw Nip44Exception('Unsupported NIP-44 version: ${raw[0]}');
    }

    final nonce = Uint8List.sublistView(raw, 1, 33);
    final ciphertext = Uint8List.sublistView(raw, 33, raw.length - 32);
    final mac = Uint8List.sublistView(raw, raw.length - 32);

    final keys = await getMessageKeys(conversationKey, nonce);
    final macInput = Uint8List(nonce.length + ciphertext.length)
      ..setRange(0, nonce.length, nonce)
      ..setRange(nonce.length, nonce.length + ciphertext.length, ciphertext);
    final expectedMac = Uint8List.fromList(
      (await _hmacSha256.calculateMac(macInput, secretKey: SecretKeyData(keys.hmacKey))).bytes,
    );

    if (!_constantTimeEquals(mac, expectedMac)) {
      throw const Nip44Exception('NIP-44 MAC verification failed');
    }

    final padded = _chacha20Process(keys.chachaKey, keys.chachaNonce, ciphertext);
    return unpad(padded);
  }

  static Uint8List _chacha20Process(
    Uint8List key,
    Uint8List nonce,
    Uint8List input,
  ) {
    final engine = ChaCha7539Engine()
      ..init(true, ParametersWithIV(KeyParameter(key), nonce));
    final out = Uint8List(input.length);
    engine.processBytes(input, 0, input.length, out, 0);
    return out;
  }

  static ECPoint _liftX(String publicKeyHex) {
    final clean = publicKeyHex.trim().toLowerCase();
    if (clean.length != 64) {
      throw const Nip44Exception('Public key must be 32-byte x-only hex');
    }
    final x = BigInt.tryParse(clean, radix: 16);
    if (x == null || x >= _curveP) {
      throw const Nip44Exception('Invalid secp256k1 x-coordinate');
    }
    final ySq = (x.modPow(BigInt.from(3), _curveP) + BigInt.from(7)) % _curveP;
    final y = ySq.modPow((_curveP + BigInt.one) ~/ BigInt.from(4), _curveP);
    if (y.modPow(BigInt.two, _curveP) != ySq) {
      throw const Nip44Exception('Point is not on secp256k1 curve');
    }
    final evenY = y.isEven ? y : _curveP - y;
    return _secp256k1.curve.createPoint(x, evenY);
  }

  static Uint8List _bigTo32Bytes(BigInt value) {
    final hexStr = value.toRadixString(16).padLeft(64, '0');
    return Uint8List.fromList(hex.decode(hexStr));
  }

  static Uint8List _random32Bytes() {
    final rng = Random.secure();
    return Uint8List.fromList(
      List<int>.generate(32, (_) => rng.nextInt(256)),
    );
  }

  static bool _constantTimeEquals(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }
}
