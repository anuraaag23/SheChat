import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';

import 'identity_keys.dart';

/// Storage security posture for SheChat's Everyday vs. Stealth modes.
enum VaultMode {
  /// Identity and chat state are sealed with a ChaCha20-Poly1305 vault key
  /// stored in platform Keychain (iOS) / Android Keystore (Android).
  everyday,

  /// Strict RAM-only mode: ephemeral keys and messages never touch storage,
  /// and any previously persisted vault records are erased on activation.
  stealth,
}

/// Abstract backing key-value store so tests can use an in-memory implementation
/// while the app uses [FlutterSecureStorage].
abstract interface class KeyValueSecretStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> deleteAll();
}

class SecureStorageSecretStore implements KeyValueSecretStore {
  SecureStorageSecretStore({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel('com.shechat.app/vault_store');

  final MethodChannel _channel;
  final Map<String, String> _fallbackRam = <String, String>{};

  @override
  Future<String?> read(String key) async {
    try {
      final val = await _channel.invokeMethod<String>('read', <String, String>{
        'key': key,
      });
      return val ?? _fallbackRam[key];
    } catch (_) {
      return _fallbackRam[key];
    }
  }

  @override
  Future<void> write(String key, String value) async {
    _fallbackRam[key] = value;
    try {
      await _channel.invokeMethod<void>('write', <String, String>{
        'key': key,
        'value': value,
      });
    } catch (_) {
      // Safe RAM fallback on Web or test harnesses without platform channels.
    }
  }

  @override
  Future<void> deleteAll() async {
    _fallbackRam.clear();
    try {
      await _channel.invokeMethod<void>('deleteAll');
    } catch (_) {}
  }
}

class InMemorySecretStore implements KeyValueSecretStore {
  final Map<String, String> _data = <String, String>{};

  Map<String, String> get debugSnapshot => Map<String, String>.unmodifiable(_data);

  @override
  Future<String?> read(String key) async => _data[key];

  @override
  Future<void> write(String key, String value) async {
    _data[key] = value;
  }

  @override
  Future<void> deleteAll() async {
    _data.clear();
  }
}

/// Persists encrypted user profile, keys, and chat state in Everyday Mode
/// and enforces RAM-only + Panic Wipe guarantees.
class LocalVault {
  LocalVault({KeyValueSecretStore? store})
      : _store = store ?? SecureStorageSecretStore();

  static const String _vaultKeyName = 'shechat_vault_master_key_v1';
  static const String _vaultStateName = 'shechat_vault_sealed_state_v1';
  static const String _vaultModeName = 'shechat_vault_mode_v1';

  static final Chacha20 _aead = Chacha20.poly1305Aead();

  final KeyValueSecretStore _store;
  Uint8List? _ramVaultKey;

  Future<VaultMode> loadMode() async {
    final raw = await _store.read(_vaultModeName);
    if (raw == 'stealth') return VaultMode.stealth;
    return VaultMode.everyday;
  }

  Future<void> setMode(VaultMode mode) async {
    if (mode == VaultMode.stealth) {
      await panicWipe();
      await _store.write(_vaultModeName, 'stealth');
    } else {
      await _store.write(_vaultModeName, 'everyday');
    }
  }

  Future<void> saveEverydayState({
    required PeerIdentity identity,
    required String nickname,
    required List<Map<String, dynamic>> messages,
    required List<Map<String, dynamic>> peers,
  }) async {
    final secrets = await identity.exportSecrets();
    final payloadJson = jsonEncode(<String, dynamic>{
      'nickname': nickname,
      'secrets': secrets,
      'messages': messages,
      'peers': peers,
    });

    final masterKey = await _getOrCreateMasterKey();
    final nonce = _randomBytes(12);
    final box = await _aead.encrypt(
      utf8.encode(payloadJson),
      secretKey: SecretKeyData(masterKey),
      nonce: nonce,
      aad: utf8.encode('shechat-vault-v1'),
    );

    final envelope = jsonEncode(<String, String>{
      'n': base64Encode(nonce),
      'c': base64Encode(box.cipherText),
      'm': base64Encode(box.mac.bytes),
    });
    await _store.write(_vaultStateName, envelope);
    await _store.write(_vaultModeName, 'everyday');
  }

  Future<VaultSnapshot?> loadEverydayState() async {
    final mode = await loadMode();
    if (mode == VaultMode.stealth) return null;

    final rawKey = await _store.read(_vaultKeyName);
    final rawEnvelope = await _store.read(_vaultStateName);
    if (rawKey == null || rawEnvelope == null) return null;

    try {
      final keyBytes = base64Decode(rawKey);
      if (keyBytes.length != 32) return null;
      _ramVaultKey = Uint8List.fromList(keyBytes);

      final env = jsonDecode(rawEnvelope) as Map<String, dynamic>;
      final nonce = base64Decode(env['n'] as String);
      final cipherText = base64Decode(env['c'] as String);
      final macBytes = base64Decode(env['m'] as String);

      final plainBytes = await _aead.decrypt(
        SecretBox(cipherText, nonce: nonce, mac: Mac(macBytes)),
        secretKey: SecretKeyData(_ramVaultKey!),
        aad: utf8.encode('shechat-vault-v1'),
      );
      final decoded = jsonDecode(utf8.decode(plainBytes)) as Map<String, dynamic>;
      final secrets = decoded['secrets'] as Map<String, dynamic>;

      final identity = await PeerIdentity.fromSeeds(
        ed25519Seed: _hexToBytes(secrets['ed25519Seed'] as String),
        x25519Seed: _hexToBytes(secrets['x25519Seed'] as String),
        nostrPrivateKeyHex: secrets['nostrPriv'] as String,
      );

      final messages = (decoded['messages'] as List<dynamic>? ?? const <dynamic>[])
          .cast<Map<String, dynamic>>();
      final peers = (decoded['peers'] as List<dynamic>? ?? const <dynamic>[])
          .cast<Map<String, dynamic>>();

      return VaultSnapshot(
        identity: identity,
        nickname: decoded['nickname'] as String? ?? 'anon',
        messages: messages,
        peers: peers,
      );
    } catch (_) {
      return null;
    }
  }

  /// Immediately wipes RAM master key material and deletes all persisted
  /// secure storage entries.
  Future<void> panicWipe() async {
    if (_ramVaultKey != null) {
      _ramVaultKey!.fillRange(0, _ramVaultKey!.length, 0);
      _ramVaultKey = null;
    }
    await _store.deleteAll();
  }

  Future<Uint8List> _getOrCreateMasterKey() async {
    if (_ramVaultKey != null && _ramVaultKey!.length == 32) {
      return _ramVaultKey!;
    }
    final existing = await _store.read(_vaultKeyName);
    if (existing != null) {
      final decoded = base64Decode(existing);
      if (decoded.length == 32) {
        _ramVaultKey = Uint8List.fromList(decoded);
        return _ramVaultKey!;
      }
    }
    final created = _randomBytes(32);
    _ramVaultKey = created;
    await _store.write(_vaultKeyName, base64Encode(created));
    return created;
  }

  static Uint8List _randomBytes(int length) {
    final rng = Random.secure();
    return Uint8List.fromList(
      List<int>.generate(length, (_) => rng.nextInt(256)),
    );
  }

  Future<void> writeAuxiliarySecret(String key, String value) =>
      _store.write(key, value);

  Future<String?> readAuxiliarySecret(String key) => _store.read(key);

  static Uint8List _hexToBytes(String hexStr) {
    final clean = hexStr.trim();
    final out = Uint8List(clean.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(clean.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }
}

class VaultSnapshot {
  VaultSnapshot({
    required this.identity,
    required this.nickname,
    required this.messages,
    required this.peers,
  });

  final PeerIdentity identity;
  final String nickname;
  final List<Map<String, dynamic>> messages;
  final List<Map<String, dynamic>> peers;
}
