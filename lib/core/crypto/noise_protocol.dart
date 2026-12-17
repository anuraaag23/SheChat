import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:convert/convert.dart';
import 'package:crypto/crypto.dart' as pkg_crypto;
import 'package:cryptography/cryptography.dart';

class NoiseProtocolException implements Exception {
  const NoiseProtocolException(this.message);
  final String message;

  @override
  String toString() => 'NoiseProtocolException: $message';
}

/// Noise Protocol CipherState using ChaCha20-Poly1305 (RFC 8439) and
/// 32 zero bits + 64-bit little-endian nonce encoding per Noise rev34.
class NoiseCipherState {
  NoiseCipherState([Uint8List? keyBytes])
      : _keyBytes = keyBytes == null ? null : Uint8List.fromList(keyBytes);

  static final Chacha20 _aead = Chacha20.poly1305Aead();
  static final Uint8List _zeros32 = Uint8List(32);

  static const int replayWindowBits = 1024;
  static const int replayWindowBytes = replayWindowBits ~/ 8;
  static const int maxTransportNonce = 0xFFFFFFFE;

  Uint8List? _keyBytes;
  int _nonce = 0;

  // 1024-bit sliding anti-replay window for Noise `NoiseSession`.
  int _highestSeen = -1;
  final Uint8List _replayBitmap = Uint8List(replayWindowBytes);

  bool get hasKey => _keyBytes != null;
  int get currentNonce => _nonce;

  void initializeKey(Uint8List? key) {
    if (_keyBytes != null) {
      _keyBytes!.fillRange(0, _keyBytes!.length, 0);
    }
    if (key == null) {
      _keyBytes = null;
    } else {
      if (key.length != 32) {
        throw const NoiseProtocolException('CipherState key must be 32 bytes');
      }
      _keyBytes = Uint8List.fromList(key);
    }
    _nonce = 0;
    _highestSeen = -1;
    _replayBitmap.fillRange(0, _replayBitmap.length, 0);
  }

  /// Wipes key material from memory.
  void dispose() {
    if (_keyBytes != null) {
      _keyBytes!.fillRange(0, _keyBytes!.length, 0);
      _keyBytes = null;
    }
  }

  static Uint8List _encodeNoiseNonce(int n) {
    if (n < 0) {
      throw const NoiseProtocolException('Negative Noise nonce');
    }
    final nonce = Uint8List(12);
    ByteData.sublistView(nonce).setUint64(4, n, Endian.little);
    return nonce;
  }

  /// Standard sequential Noise `EncryptWithAd` used inside handshakes.
  Future<Uint8List> encryptWithAd(Uint8List ad, Uint8List plaintext) async {
    final keyBytes = _keyBytes;
    if (keyBytes == null) return Uint8List.fromList(plaintext);
    if (_nonce >= 0x7FFFFFFFFFFFFFFE) {
      throw const NoiseProtocolException('Noise nonce exhausted');
    }
    final nonce = _encodeNoiseNonce(_nonce++);
    final box = await _aead.encrypt(
      plaintext,
      secretKey: SecretKeyData(keyBytes),
      nonce: nonce,
      aad: ad,
    );
    final out = Uint8List(box.cipherText.length + 16);
    out.setRange(0, box.cipherText.length, box.cipherText);
    out.setRange(box.cipherText.length, out.length, box.mac.bytes);
    return out;
  }

  /// Standard sequential Noise `DecryptWithAd` used inside handshakes.
  Future<Uint8List> decryptWithAd(Uint8List ad, Uint8List ciphertext) async {
    final keyBytes = _keyBytes;
    if (keyBytes == null) return Uint8List.fromList(ciphertext);
    if (ciphertext.length < 16) {
      throw const NoiseProtocolException('Ciphertext shorter than 16-byte MAC');
    }
    if (_nonce >= 0x7FFFFFFFFFFFFFFE) {
      throw const NoiseProtocolException('Noise nonce exhausted');
    }
    final nonce = _encodeNoiseNonce(_nonce);
    final ctLen = ciphertext.length - 16;
    final box = SecretBox(
      Uint8List.sublistView(ciphertext, 0, ctLen),
      nonce: nonce,
      mac: Mac(Uint8List.sublistView(ciphertext, ctLen)),
    );
    try {
      final plain = await _aead.decrypt(
        box,
        secretKey: SecretKeyData(keyBytes),
        aad: ad,
      );
      _nonce++;
      return Uint8List.fromList(plain);
    } on SecretBoxAuthenticationError {
      throw const NoiseProtocolException('AEAD authentication failed');
    }
  }

  /// SheChat transport encryption: `[4-byte BE nonce][ciphertext + 16B MAC]`.
  Future<Uint8List> encryptTransport(Uint8List ad, Uint8List plaintext) async {
    final keyBytes = _keyBytes;
    if (keyBytes == null) {
      throw const NoiseProtocolException('Transport CipherState not keyed');
    }
    if (_nonce > maxTransportNonce) {
      throw const NoiseProtocolException('Noise transport 32-bit nonce exhausted');
    }
    final seq = _nonce++;
    final nonce = _encodeNoiseNonce(seq);

    final box = await _aead.encrypt(
      plaintext,
      secretKey: SecretKeyData(keyBytes),
      nonce: nonce,
      aad: ad,
    );

    final out = Uint8List(4 + box.cipherText.length + 16);
    ByteData.sublistView(out).setUint32(0, seq, Endian.big);
    out.setRange(4, 4 + box.cipherText.length, box.cipherText);
    out.setRange(4 + box.cipherText.length, out.length, box.mac.bytes);
    return out;
  }

  /// Transport decryption with a 1024-packet sliding anti-replay window.
  Future<Uint8List> decryptTransport(Uint8List ad, Uint8List frame) async {
    final keyBytes = _keyBytes;
    if (keyBytes == null) {
      throw const NoiseProtocolException('Transport CipherState not keyed');
    }
    if (frame.length < 4 + 16) {
      throw const NoiseProtocolException('Truncated transport ciphertext');
    }
    final seq = ByteData.sublistView(frame).getUint32(0, Endian.big);
    if (seq > maxTransportNonce) {
      throw const NoiseProtocolException('Invalid transport sequence number');
    }
    if (!_isSeqAcceptable(seq)) {
      throw const NoiseProtocolException('Replayed or expired transport packet');
    }

    final nonce = _encodeNoiseNonce(seq);
    final ct = Uint8List.sublistView(frame, 4, frame.length - 16);
    final mac = Mac(Uint8List.sublistView(frame, frame.length - 16));
    try {
      final plain = await _aead.decrypt(
        SecretBox(ct, nonce: nonce, mac: mac),
        secretKey: SecretKeyData(keyBytes),
        aad: ad,
      );
      _recordSeq(seq);
      return Uint8List.fromList(plain);
    } on SecretBoxAuthenticationError {
      throw const NoiseProtocolException('Transport AEAD authentication failed');
    }
  }

  bool _isSeqAcceptable(int seq) {
    if (_highestSeen < 0) return true;
    if (seq > _highestSeen) return true;
    final diff = _highestSeen - seq;
    if (diff >= replayWindowBits) return false;
    final byteIndex = diff >> 3;
    final bitMask = 1 << (diff & 7);
    return (_replayBitmap[byteIndex] & bitMask) == 0;
  }

  void _recordSeq(int seq) {
    if (_highestSeen < 0) {
      _highestSeen = seq;
      _replayBitmap.fillRange(0, _replayBitmap.length, 0);
      _replayBitmap[0] = 0x01;
      return;
    }
    if (seq > _highestSeen) {
      final shift = seq - _highestSeen;
      if (shift >= replayWindowBits) {
        _replayBitmap.fillRange(0, _replayBitmap.length, 0);
      } else {
        _shiftBitmapLeft(shift);
      }
      _highestSeen = seq;
      _replayBitmap[0] |= 0x01;
    } else {
      final diff = _highestSeen - seq;
      final byteIndex = diff >> 3;
      final bitMask = 1 << (diff & 7);
      _replayBitmap[byteIndex] |= bitMask;
    }
  }

  void _shiftBitmapLeft(int shiftBits) {
    final byteShift = shiftBits >> 3;
    final bitShift = shiftBits & 7;
    for (var i = replayWindowBytes - 1; i >= 0; i--) {
      final srcIdx = i - byteShift;
      if (srcIdx < 0) {
        _replayBitmap[i] = 0;
      } else {
        var val = (_replayBitmap[srcIdx] << bitShift) & 0xFF;
        if (bitShift > 0 && srcIdx - 1 >= 0) {
          val |= (_replayBitmap[srcIdx - 1] >> (8 - bitShift)) & 0xFF;
        }
        _replayBitmap[i] = val;
      }
    }
  }

  /// Noise `REKEY()` via encrypting 32 zero bytes at nonce 2^64-1.
  Future<void> rekey() async {
    final keyBytes = _keyBytes;
    if (keyBytes == null) return;
    final maxNonce = Uint8List(12);
    maxNonce.fillRange(4, 12, 0xFF);
    final box = await _aead.encrypt(
      _zeros32,
      secretKey: SecretKeyData(keyBytes),
      nonce: maxNonce,
    );
    keyBytes.setRange(0, 32, box.cipherText.take(32));
  }
}

/// Noise Protocol SymmetricState (`SHA256`, `ChaChaPoly`).
class NoiseSymmetricState {
  NoiseSymmetricState._(this._h, this._ck);

  static final Sha256 _sha256 = Sha256();
  static final Hmac _hmacSha256 = Hmac.sha256();

  final Uint8List _h;
  final Uint8List _ck;
  final NoiseCipherState _cipher = NoiseCipherState();

  static Future<NoiseSymmetricState> initialize(String protocolName) async {
    final nameBytes = utf8.encode(protocolName);
    late Uint8List h;
    if (nameBytes.length <= 32) {
      h = Uint8List(32)..setRange(0, nameBytes.length, nameBytes);
    } else {
      final digest = await _sha256.hash(nameBytes);
      h = Uint8List.fromList(digest.bytes);
    }
    return NoiseSymmetricState._(h, Uint8List.fromList(h));
  }

  Uint8List get handshakeHash => Uint8List.fromList(_h);

  Future<void> mixHash(Uint8List data) async {
    final combined = Uint8List(_h.length + data.length);
    combined.setRange(0, _h.length, _h);
    combined.setRange(_h.length, combined.length, data);
    final digest = await _sha256.hash(combined);
    _h.setRange(0, 32, digest.bytes);
  }

  Future<void> mixKey(Uint8List inputKeyMaterial) async {
    final outputs = await _hkdf(_ck, inputKeyMaterial, 2);
    _ck.setRange(0, 32, outputs[0]);
    _cipher.initializeKey(outputs[1]);
  }

  Future<Uint8List> encryptAndHash(Uint8List plaintext) async {
    final ciphertext = await _cipher.encryptWithAd(_h, plaintext);
    await mixHash(ciphertext);
    return ciphertext;
  }

  Future<Uint8List> decryptAndHash(Uint8List ciphertext) async {
    final plaintext = await _cipher.decryptWithAd(_h, ciphertext);
    await mixHash(ciphertext);
    return plaintext;
  }

  Future<(NoiseCipherState, NoiseCipherState)> split() async {
    final outputs = await _hkdf(_ck, Uint8List(0), 2);
    final c1 = NoiseCipherState(outputs[0]);
    final c2 = NoiseCipherState(outputs[1]);
    _ck.fillRange(0, _ck.length, 0);
    _cipher.dispose();
    return (c1, c2);
  }

  static Future<List<Uint8List>> _hkdf(
    Uint8List chainingKey,
    Uint8List ikm,
    int numOutputs,
  ) async {
    final tempMac = await _hmacSha256.calculateMac(
      ikm,
      secretKey: SecretKeyData(chainingKey),
    );
    final tempKey = SecretKeyData(tempMac.bytes);

    final out1Mac = await _hmacSha256.calculateMac(
      const <int>[0x01],
      secretKey: tempKey,
    );
    final out1 = Uint8List.fromList(out1Mac.bytes);
    if (numOutputs == 1) return <Uint8List>[out1];

    final in2 = Uint8List(out1.length + 1)
      ..setRange(0, out1.length, out1)
      ..[out1.length] = 0x02;
    final out2Mac = await _hmacSha256.calculateMac(in2, secretKey: tempKey);
    final out2 = Uint8List.fromList(out2Mac.bytes);
    return <Uint8List>[out1, out2];
  }

  void dispose() {
    _h.fillRange(0, _h.length, 0);
    _ck.fillRange(0, _ck.length, 0);
    _cipher.dispose();
  }
}

/// Result of completing a Noise_XX handshake.
class NoiseSession {
  NoiseSession({
    required this.sendCipher,
    required this.receiveCipher,
    required this.remoteStaticPublicKey,
    required this.handshakeHash,
    DateTime? createdAt,
  }) : createdAt = createdAt ?? DateTime.now();

  static const int rekeyTimeLimitMs = 3600000;
  static const int rekeyMessageLimit = 10000;

  final NoiseCipherState sendCipher;
  final NoiseCipherState receiveCipher;
  final Uint8List remoteStaticPublicKey;
  final Uint8List handshakeHash;
  final DateTime createdAt;
  int messagesReceived = 0;

  bool get needsRekey {
    final ageMs = DateTime.now().difference(createdAt).inMilliseconds;
    return ageMs > rekeyTimeLimitMs ||
        (sendCipher.currentNonce + messagesReceived) >= rekeyMessageLimit;
  }

  /// Encrypts using mesh transport framing (`ad = empty`, `[4B BE nonce][ct+mac]`).
  Future<Uint8List> encrypt(Uint8List plaintext) =>
      sendCipher.encryptTransport(Uint8List(0), plaintext);

  /// Decrypts using mesh transport framing (`ad = empty`, `[4B BE nonce][ct+mac]`).
  Future<Uint8List> decrypt(Uint8List frame) async {
    final plain = await receiveCipher.decryptTransport(Uint8List(0), frame);
    messagesReceived++;
    return plain;
  }

  void dispose() {
    sendCipher.dispose();
    receiveCipher.dispose();
  }
}

/// Interactive `Noise_XX_25519_ChaChaPoly_SHA256` 3-message handshake:
/// - Message 1 (I -> R): `e`
/// - Message 2 (R -> I): `e, ee, s, es`
/// - Message 3 (I -> R): `s, se`
class NoiseXXHandshake {
  NoiseXXHandshake._({
    required this.isInitiator,
    required this.localStaticKeyPair,
    required Uint8List localStaticPublicBytes,
    required this._symmetric,
    required this._prologue,
  }) : _localStaticPublic = localStaticPublicBytes;

  static const String protocolName = 'Noise_XX_25519_ChaChaPoly_SHA256';
  static final X25519 _x25519 = X25519();

  final bool isInitiator;
  final SimpleKeyPair localStaticKeyPair;
  final Uint8List _localStaticPublic;
  final NoiseSymmetricState _symmetric;
  final Uint8List _prologue;

  SimpleKeyPair? _ephemeralKeyPair;
  Uint8List? _remoteEphemeralPublic;
  Uint8List? _remoteStaticPublic;
  int _step = 0;

  static Future<NoiseXXHandshake> create({
    required bool isInitiator,
    required SimpleKeyPair localStaticKeyPair,
    Uint8List? prologue,
  }) async {
    final pub = await localStaticKeyPair.extractPublicKey();
    final symmetric = await NoiseSymmetricState.initialize(protocolName);
    final pro = prologue ?? Uint8List(0);
    await symmetric.mixHash(pro);
    return NoiseXXHandshake._(
      isInitiator: isInitiator,
      localStaticKeyPair: localStaticKeyPair,
      localStaticPublicBytes: Uint8List.fromList(pub.bytes),
      symmetric: symmetric,
      prologue: pro,
    );
  }

  bool get isComplete => _step == 3;
  Uint8List get prologue => _prologue;

  /// Produces the next handshake message bytes.
  /// - Initiator step 0: message 1 (`-> e`)
  /// - Responder step 1: message 2 (`<- e, ee, s, es`)
  /// - Initiator step 2: message 3 (`-> s, se`) -> session ready!
  Future<(Uint8List message, NoiseSession? session)> writeMessage([
    Uint8List? payload,
  ]) async {
    final msgPayload = payload ?? Uint8List(0);
    if (isInitiator && _step == 0) {
      final e = await _x25519.newKeyPair();
      _ephemeralKeyPair = e;
      final ePub = Uint8List.fromList((await e.extractPublicKey()).bytes);
      await _symmetric.mixHash(ePub);
      final ct = await _symmetric.encryptAndHash(msgPayload);
      _step = 1;
      final out = Uint8List(32 + ct.length)
        ..setRange(0, 32, ePub)
        ..setRange(32, 32 + ct.length, ct);
      return (out, null);
    }

    if (!isInitiator && _step == 1) {
      final re = _remoteEphemeralPublic!;
      final e = await _x25519.newKeyPair();
      _ephemeralKeyPair = e;
      final ePub = Uint8List.fromList((await e.extractPublicKey()).bytes);
      await _symmetric.mixHash(ePub);

      final ee = await _dh(e, re);
      await _symmetric.mixKey(ee);

      final encS = await _symmetric.encryptAndHash(_localStaticPublic);
      final es = await _dh(localStaticKeyPair, re);
      await _symmetric.mixKey(es);

      final ct = await _symmetric.encryptAndHash(msgPayload);
      _step = 2;

      final out = BytesBuilder(copy: false)
        ..add(ePub)
        ..add(encS)
        ..add(ct);
      return (out.toBytes(), null);
    }

    if (isInitiator && _step == 2) {
      final re = _remoteEphemeralPublic!;
      final encS = await _symmetric.encryptAndHash(_localStaticPublic);
      final se = await _dh(localStaticKeyPair, re);
      await _symmetric.mixKey(se);
      final ct = await _symmetric.encryptAndHash(msgPayload);
      _step = 3;

      final (c1, c2) = await _symmetric.split();
      final session = NoiseSession(
        sendCipher: c1,
        receiveCipher: c2,
        remoteStaticPublicKey: _remoteStaticPublic!,
        handshakeHash: _symmetric.handshakeHash,
      );
      final out = BytesBuilder(copy: false)
        ..add(encS)
        ..add(ct);
      return (out.toBytes(), session);
    }

    throw NoiseProtocolException(
      'Invalid writeMessage state: isInitiator=$isInitiator step=$_step',
    );
  }

  /// Processes an incoming handshake message and returns the decrypted payload
  /// plus the finalized [NoiseSession] once the handshake completes.
  Future<(Uint8List payload, NoiseSession? session)> readMessage(
    Uint8List message,
  ) async {
    if (!isInitiator && _step == 0) {
      if (message.length < 32) {
        throw const NoiseProtocolException('Truncated Noise_XX msg1');
      }
      final re = Uint8List.fromList(Uint8List.sublistView(message, 0, 32));
      _remoteEphemeralPublic = re;
      await _symmetric.mixHash(re);
      final payload = await _symmetric.decryptAndHash(
        Uint8List.sublistView(message, 32),
      );
      _step = 1;
      return (payload, null);
    }

    if (isInitiator && _step == 1) {
      // e (32) + encS (32 + 16 MAC = 48) + payload+MAC (>= 16)
      if (message.length < 32 + 48 + 16) {
        throw const NoiseProtocolException('Truncated Noise_XX msg2');
      }
      final re = Uint8List.fromList(Uint8List.sublistView(message, 0, 32));
      _remoteEphemeralPublic = re;
      await _symmetric.mixHash(re);

      final ee = await _dh(_ephemeralKeyPair!, re);
      await _symmetric.mixKey(ee);

      final encS = Uint8List.sublistView(message, 32, 32 + 48);
      final rs = await _symmetric.decryptAndHash(encS);
      if (rs.length != 32) {
        throw const NoiseProtocolException('Invalid remote static key length');
      }
      _remoteStaticPublic = rs;

      final es = await _dh(_ephemeralKeyPair!, rs);
      await _symmetric.mixKey(es);

      final payload = await _symmetric.decryptAndHash(
        Uint8List.sublistView(message, 32 + 48),
      );
      _step = 2;
      return (payload, null);
    }

    if (!isInitiator && _step == 2) {
      // encS (32 + 16 MAC = 48) + payload+MAC (>= 16)
      if (message.length < 48 + 16) {
        throw const NoiseProtocolException('Truncated Noise_XX msg3');
      }
      final encS = Uint8List.sublistView(message, 0, 48);
      final rs = await _symmetric.decryptAndHash(encS);
      if (rs.length != 32) {
        throw const NoiseProtocolException('Invalid remote static key length');
      }
      _remoteStaticPublic = rs;

      final se = await _dh(_ephemeralKeyPair!, rs);
      await _symmetric.mixKey(se);

      final payload = await _symmetric.decryptAndHash(
        Uint8List.sublistView(message, 48),
      );
      _step = 3;

      final (c1, c2) = await _symmetric.split();
      final session = NoiseSession(
        sendCipher: c2, // responder writes on c2, reads on c1
        receiveCipher: c1,
        remoteStaticPublicKey: rs,
        handshakeHash: _symmetric.handshakeHash,
      );
      return (payload, session);
    }

    throw NoiseProtocolException(
      'Invalid readMessage state: isInitiator=$isInitiator step=$_step',
    );
  }

  static Future<Uint8List> _dh(
    SimpleKeyPair localKeyPair,
    Uint8List remotePublicBytes,
  ) async {
    final shared = await _x25519.sharedSecretKey(
      keyPair: localKeyPair,
      remotePublicKey: SimplePublicKey(
        remotePublicBytes,
        type: KeyPairType.x25519,
      ),
    );
    return Uint8List.fromList(await shared.extractBytes());
  }

  void dispose() {
    _symmetric.dispose();
  }
}

/// One-way authenticated `Noise_X_25519_ChaChaPoly_SHA256` sealed envelope
/// used for store-and-forward courier mail (using recipient's one-time prekey
/// or static X25519 key when no prekey is cached).
abstract final class NoiseXSealedBox {
  static const String protocolName = 'Noise_X_25519_ChaChaPoly_SHA256';
  static final X25519 _x25519 = X25519();

  static Future<Uint8List> seal({
    required SimpleKeyPair senderStaticKeyPair,
    required Uint8List recipientPublicKey,
    required Uint8List plaintext,
    Uint8List? prologue,
  }) async {
    if (recipientPublicKey.length != 32) {
      throw const NoiseProtocolException('Recipient public key must be 32 bytes');
    }
    final sPub = Uint8List.fromList(
      (await senderStaticKeyPair.extractPublicKey()).bytes,
    );
    final sym = await NoiseSymmetricState.initialize(protocolName);
    try {
      await sym.mixHash(prologue ?? Uint8List(0));
      await sym.mixHash(recipientPublicKey);

      final e = await _x25519.newKeyPair();
      final ePub = Uint8List.fromList((await e.extractPublicKey()).bytes);
      await sym.mixHash(ePub);

      final es = await _dh(e, recipientPublicKey);
      await sym.mixKey(es);

      final encS = await sym.encryptAndHash(sPub);
      final ss = await _dh(senderStaticKeyPair, recipientPublicKey);
      await sym.mixKey(ss);

      final encPayload = await sym.encryptAndHash(plaintext);

      final builder = BytesBuilder(copy: false)
        ..add(ePub)
        ..add(encS)
        ..add(encPayload);
      return builder.toBytes();
    } finally {
      sym.dispose();
    }
  }

  static Future<(Uint8List plaintext, Uint8List senderStaticPublicKey)> open({
    required SimpleKeyPair recipientKeyPair,
    required Uint8List sealedBytes,
    Uint8List? prologue,
  }) async {
    // e (32) + encS (48) + payload+MAC (>= 16)
    if (sealedBytes.length < 32 + 48 + 16) {
      throw const NoiseProtocolException('Truncated Noise_X sealed envelope');
    }
    final rPub = Uint8List.fromList(
      (await recipientKeyPair.extractPublicKey()).bytes,
    );
    final sym = await NoiseSymmetricState.initialize(protocolName);
    try {
      await sym.mixHash(prologue ?? Uint8List(0));
      await sym.mixHash(rPub);

      final ePub = Uint8List.fromList(Uint8List.sublistView(sealedBytes, 0, 32));
      await sym.mixHash(ePub);

      final es = await _dh(recipientKeyPair, ePub);
      await sym.mixKey(es);

      final encS = Uint8List.sublistView(sealedBytes, 32, 32 + 48);
      final senderStaticPub = await sym.decryptAndHash(encS);
      if (senderStaticPub.length != 32) {
        throw const NoiseProtocolException('Invalid sender static key in Noise_X');
      }

      final ss = await _dh(recipientKeyPair, senderStaticPub);
      await sym.mixKey(ss);

      final plaintext = await sym.decryptAndHash(
        Uint8List.sublistView(sealedBytes, 32 + 48),
      );
      return (plaintext, senderStaticPub);
    } finally {
      sym.dispose();
    }
  }

  static Future<Uint8List> _dh(
    SimpleKeyPair localKeyPair,
    Uint8List remotePublicBytes,
  ) async {
    final shared = await _x25519.sharedSecretKey(
      keyPair: localKeyPair,
      remotePublicKey: SimplePublicKey(
        remotePublicBytes,
        type: KeyPairType.x25519,
      ),
    );
    return Uint8List.fromList(await shared.extractBytes());
  }
}

/// Official `NoiseChannelEncryption` matching Android & iOS (`PBKDF2WithHmacSHA256`,
/// `100,000` iterations, salt = UTF-8 channel name) + `AES-256-GCM` (`12B IV + ct + 16B tag`).
class NoiseChannelEncryption {
  static const int pbkdf2Iterations = 100000;
  static const int aesKeyBits = 256;

  static final Pbkdf2 _pbkdf2 = Pbkdf2(
    macAlgorithm: Hmac.sha256(),
    iterations: pbkdf2Iterations,
    bits: aesKeyBits,
  );
  static final AesGcm _aesGcm = AesGcm.with256bits();
  static final Random _rng = Random.secure();

  final Map<String, Uint8List> _channelKeys = <String, Uint8List>{};
  final Map<String, String> _channelPasswords = <String, String>{};

  static String normalizeChannel(String channel) {
    final trimmed = channel.trim().toLowerCase();
    return trimmed.startsWith('#') ? trimmed : '#$trimmed';
  }

  Set<String> get lockedChannelNames =>
      Set<String>.unmodifiable(_channelKeys.keys);

  bool hasChannelKey(String channel) =>
      _channelKeys.containsKey(normalizeChannel(channel));

  Future<void> setChannelPassword(String password, String channel) async {
    if (password.isEmpty) return;
    final norm = normalizeChannel(channel);
    final key = await deriveChannelKey(password, norm);
    _channelKeys[norm] = key;
    _channelPasswords[norm] = password;
  }

  void removeChannelPassword(String channel) {
    final norm = normalizeChannel(channel);
    _channelKeys.remove(norm);
    _channelPasswords.remove(norm);
  }

  void clear() {
    for (final k in _channelKeys.values) {
      k.fillRange(0, k.length, 0);
    }
    _channelKeys.clear();
    _channelPasswords.clear();
  }

  static Future<Uint8List> deriveChannelKey(
    String password,
    String channel,
  ) async {
    final norm = normalizeChannel(channel);
    final secretKey = await _pbkdf2.deriveKey(
      secretKey: SecretKeyData(utf8.encode(password)),
      nonce: utf8.encode(norm),
    );
    return Uint8List.fromList(await secretKey.extractBytes());
  }

  Future<Uint8List> encryptChannelMessage(String message, String channel) async {
    final norm = normalizeChannel(channel);
    final key = _channelKeys[norm];
    if (key == null) {
      throw NoiseProtocolException('No encryption key set for $norm');
    }
    final iv = Uint8List.fromList(List<int>.generate(12, (_) => _rng.nextInt(256)));
    final box = await _aesGcm.encrypt(
      utf8.encode(message),
      secretKey: SecretKeyData(key),
      nonce: iv,
    );
    final out = Uint8List(12 + box.cipherText.length + 16);
    out.setRange(0, 12, iv);
    out.setRange(12, 12 + box.cipherText.length, box.cipherText);
    out.setRange(12 + box.cipherText.length, out.length, box.mac.bytes);
    return out;
  }

  Future<String?> decryptChannelMessage(Uint8List data, String channel) async {
    final norm = normalizeChannel(channel);
    final key = _channelKeys[norm];
    if (key == null || data.length < 12 + 16) return null;
    final iv = Uint8List.sublistView(data, 0, 12);
    final ct = Uint8List.sublistView(data, 12, data.length - 16);
    final mac = Mac(Uint8List.sublistView(data, data.length - 16));
    try {
      final plain = await _aesGcm.decrypt(
        SecretBox(ct, nonce: iv, mac: mac),
        secretKey: SecretKeyData(key),
      );
      return utf8.decode(plain, allowMalformed: true);
    } on SecretBoxAuthenticationError {
      return null;
    }
  }

  String? calculateKeyCommitment(String channel) {
    final norm = normalizeChannel(channel);
    final key = _channelKeys[norm];
    if (key == null) return null;
    return hex.encode(pkg_crypto.sha256.convert(key).bytes);
  }
}
