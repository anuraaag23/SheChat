import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:convert/convert.dart';
import 'package:crypto/crypto.dart' as dart_crypto;
import 'package:pointycastle/export.dart' as pc;

import '../nostr/blossom_client.dart';

/// Represents a single Cashu bearer proof `(id, amount, secret, C)`.
class CashuProof {
  const CashuProof({
    required this.id,
    required this.amount,
    required this.secret,
    required this.cHex,
    this.mintUrl,
    this.unit = 'sat',
    this.dleq,
  });

  final String id;
  final int amount;
  final String secret;
  final String cHex;
  final String? mintUrl;
  final String unit;
  final Map<String, dynamic>? dleq;

  Map<String, dynamic> toMintJson() => <String, dynamic>{
    'id': id,
    'amount': amount,
    'secret': secret,
    'C': cHex,
  };

  Map<String, dynamic> toStorageJson() => <String, dynamic>{
    'id': id,
    'amount': amount,
    'secret': secret,
    'C': cHex,
    if (mintUrl != null) 'mintUrl': mintUrl,
    'unit': unit,
    if (dleq != null) 'dleq': dleq,
  };

  static CashuProof? tryFromJson(
    Map<String, dynamic> json, {
    String? fallbackMintUrl,
    String fallbackUnit = 'sat',
  }) {
    try {
      final id = json['id']?.toString() ?? '';
      final amount = (json['amount'] as num).toInt();
      final secret = json['secret']?.toString() ?? '';
      final cHex = (json['C'] ?? json['c'] ?? '').toString().toLowerCase();
      if (id.isEmpty || amount <= 0 || secret.isEmpty || cHex.length < 66) {
        return null;
      }
      return CashuProof(
        id: id,
        amount: amount,
        secret: secret,
        cHex: cHex,
        mintUrl: (json['mintUrl'] as String?) ?? fallbackMintUrl,
        unit: (json['unit'] as String?) ?? fallbackUnit,
        dleq: (json['dleq'] as Map?)?.cast<String, dynamic>(),
      );
    } catch (_) {
      return null;
    }
  }
}

/// Decoded Cashu bearer token (`cashuA` v3 JSON or `cashuB` v4 CBOR).
class CashuToken {
  const CashuToken({
    required this.rawToken,
    required this.version,
    required this.mintUrl,
    required this.unit,
    required this.proofs,
    this.memo,
  });

  final String rawToken;
  final String version; // 'A' or 'B'
  final String mintUrl;
  final String unit;
  final List<CashuProof> proofs;
  final String? memo;

  int get totalAmount => proofs.fold<int>(0, (sum, p) => sum + p.amount);

  String get digestHex =>
      hex.encode(dart_crypto.sha256.convert(utf8.encode(rawToken)).bytes);
}

enum CashuClaimStatus { claimed, alreadyClaimed, failed }

class CashuClaimResult {
  const CashuClaimResult({
    required this.status,
    required this.message,
    this.amountSats = 0,
    this.mintUrl,
  });

  final CashuClaimStatus status;
  final String message;
  final int amountSats;
  final String? mintUrl;
}

/// Pure-Dart NUT-00 (`cashuA` + `cashuB`), NUT-02, NUT-03 (`swap` BDHKE), and NUT-07
/// Cashu eCash wallet with strict HTTPS/SSRF mint verification and wipe support.
class CashuWallet {
  CashuWallet({
    this._httpClientFactory,
    this._allowLocalhostForTest = false,
    this._routedOverTor = false,
  });

  static const String defaultMintUrl = 'https://mint.minibits.cash/Bitcoin';
  static final RegExp _tokenRegex = RegExp(
    r'(?<![A-Za-z0-9])(cashu[AB][A-Za-z0-9_\-+/=]{12,})',
  );
  static final Random _rng = Random.secure();
  static final pc.ECDomainParameters _secp256k1 = pc.ECDomainParameters(
    'secp256k1',
  );

  final Future<HttpClient> Function()? _httpClientFactory;
  final bool _allowLocalhostForTest;
  bool _routedOverTor;

  final List<CashuProof> _proofs = <CashuProof>[];
  final Set<String> _claimedDigests = <String>{};
  String _preferredMintUrl = defaultMintUrl;

  void setRoutedOverTor(bool value) {
    _routedOverTor = value;
  }

  String get preferredMintUrl => _preferredMintUrl;

  set preferredMintUrl(String url) {
    final clean = url.trim();
    if (clean.isNotEmpty) {
      RemoteUrlSecurity.validateHttpsUrl(
        clean,
        allowLocalhostForTest: _allowLocalhostForTest,
      );
      _preferredMintUrl = clean.replaceAll(RegExp(r'/+$'), '');
    }
  }

  int get balanceSats => _proofs.fold<int>(0, (s, p) => s + p.amount);

  List<CashuProof> get proofs => List<CashuProof>.unmodifiable(_proofs);

  Map<String, int> get balanceByMint {
    final map = <String, int>{};
    for (final p in _proofs) {
      final m = p.mintUrl ?? _preferredMintUrl;
      map[m] = (map[m] ?? 0) + p.amount;
    }
    return map;
  }

  bool isTokenClaimed(String rawToken) {
    final digest = hex.encode(
      dart_crypto.sha256.convert(utf8.encode(rawToken.trim())).bytes,
    );
    return _claimedDigests.contains(digest);
  }

  /// Extracts unique syntactically valid `cashuA` / `cashuB` tokens inside [text].
  static List<CashuToken> extractTokens(String text) {
    final out = <CashuToken>[];
    final seen = <String>{};
    for (final match in _tokenRegex.allMatches(text)) {
      final candidate = match.group(1);
      if (candidate == null || !seen.add(candidate)) continue;
      final parsed = tryDecodeToken(candidate);
      if (parsed != null) out.add(parsed);
    }
    return out;
  }

  /// Decodes either a `cashuA` (v3 JSON) or `cashuB` (v4 CBOR) token string.
  static CashuToken? tryDecodeToken(String raw) {
    final trimmed = raw.trim();
    if (trimmed.startsWith('cashuA')) {
      return _decodeCashuA(trimmed);
    }
    if (trimmed.startsWith('cashuB')) {
      return _decodeCashuB(trimmed);
    }
    return null;
  }

  /// Encodes a `cashuA` (v3 JSON) token string.
  static String encodeCashuA({
    required String mintUrl,
    required List<CashuProof> proofs,
    String unit = 'sat',
    String? memo,
  }) {
    final payload = <String, dynamic>{
      'token': <Map<String, dynamic>>[
        <String, dynamic>{
          'mint': mintUrl,
          'proofs': proofs.map((p) => p.toMintJson()).toList(growable: false),
        },
      ],
      'unit': unit,
      if (memo != null && memo.isNotEmpty) 'memo': memo,
    };
    final b64 = _encodeBase64UrlNoPad(utf8.encode(jsonEncode(payload)));
    return 'cashuA$b64';
  }

  /// Encodes a `cashuB` (v4 CBOR) compact token string.
  static String encodeCashuB({
    required String mintUrl,
    required List<CashuProof> proofs,
    String unit = 'sat',
    String? memo,
  }) {
    final byKeyset = <String, List<CashuProof>>{};
    for (final p in proofs) {
      byKeyset.putIfAbsent(p.id, () => <CashuProof>[]).add(p);
    }
    final tokenGroups = <Map<String, dynamic>>[];
    for (final entry in byKeyset.entries) {
      tokenGroups.add(<String, dynamic>{
        'i': Uint8List.fromList(hex.decode(entry.key)),
        'p': entry.value
            .map(
              (p) => <String, dynamic>{
                'a': p.amount,
                's': p.secret,
                'c': Uint8List.fromList(hex.decode(p.cHex)),
              },
            )
            .toList(growable: false),
      });
    }
    final doc = <String, dynamic>{
      'm': mintUrl,
      'u': unit,
      't': tokenGroups,
      if (memo != null && memo.isNotEmpty) 'd': memo,
    };
    final cborBytes = _CborCodec.encode(doc);
    return 'cashuB${_encodeBase64UrlNoPad(cborBytes)}';
  }

  /// Swaps an incoming token against its Cashu Mint (NUT-03 BDHKE) so the sender
  /// can no longer double-spend those proofs, then credits fresh proofs locally.
  Future<CashuClaimResult> claimToken(String rawToken) async {
    final token = tryDecodeToken(rawToken);
    if (token == null) {
      return const CashuClaimResult(
        status: CashuClaimStatus.failed,
        message: 'Invalid Cashu token format',
      );
    }
    if (_claimedDigests.contains(token.digestHex)) {
      return CashuClaimResult(
        status: CashuClaimStatus.alreadyClaimed,
        message: 'Token already claimed (${token.totalAmount} ${token.unit})',
        amountSats: token.totalAmount,
        mintUrl: token.mintUrl,
      );
    }

    try {
      final mintUri = RemoteUrlSecurity.validateHttpsUrl(
        token.mintUrl,
        allowLocalhostForTest: _allowLocalhostForTest,
      );
      await RemoteUrlSecurity.verifyDirectDnsTarget(
        mintUri,
        routedOverTor: _routedOverTor,
        allowLocalhostForTest: _allowLocalhostForTest,
      );

      final (keysetId, pubKeysByAmount) = await _fetchActiveKeyset(
        token.mintUrl,
        unit: token.unit,
      );
      final targetAmounts = decomposeAmounts(token.totalAmount);
      final swapOutputs = _createBlindedOutputs(
        keysetId: keysetId,
        amounts: targetAmounts,
      );

      final signatures = await _postSwap(
        mintUrl: token.mintUrl,
        inputs: token.proofs,
        outputs: swapOutputs.map((o) => o.blindedJson).toList(growable: false),
      );
      if (signatures.length != swapOutputs.length) {
        return const CashuClaimResult(
          status: CashuClaimStatus.failed,
          message: 'Mint returned mismatched signature count',
        );
      }

      final freshProofs = _unblindSignatures(
        outputs: swapOutputs,
        signatures: signatures,
        pubKeysByAmount: pubKeysByAmount,
        mintUrl: token.mintUrl,
        unit: token.unit,
      );

      _proofs.addAll(freshProofs);
      _claimedDigests.add(token.digestHex);
      _preferredMintUrl = token.mintUrl.replaceAll(RegExp(r'/+$'), '');
      return CashuClaimResult(
        status: CashuClaimStatus.claimed,
        message: 'Claimed ${token.totalAmount} ${token.unit} via Cashu Mint swap',
        amountSats: token.totalAmount,
        mintUrl: token.mintUrl,
      );
    } catch (e) {
      return CashuClaimResult(
        status: CashuClaimStatus.failed,
        message: 'Mint swap failed: $e',
        mintUrl: token.mintUrl,
      );
    }
  }

  /// Creates an outgoing Cashu token for [amountSats]. Works **100% offline**
  /// when local proofs form an exact subset sum; otherwise swaps for exact
  /// change with the mint via NUT-03 before generating the bearer token.
  Future<CashuToken> createSendToken(
    int amountSats, {
    String? mintUrl,
    String? memo,
    bool preferV4 = true,
  }) async {
    if (amountSats <= 0) {
      throw const FormatException('Amount must be positive');
    }
    final targetMint = (mintUrl ?? _chooseBestMint(amountSats))
        .trim()
        .replaceAll(RegExp(r'/+$'), '');
    final mintProofs = _proofs
        .where((p) => (p.mintUrl ?? _preferredMintUrl) == targetMint)
        .toList();
    final available = mintProofs.fold<int>(0, (s, p) => s + p.amount);
    if (available < amountSats) {
      throw StateError(
        'Insufficient balance on $targetMint (have $available sats, need $amountSats sats)',
      );
    }

    // Try exact subset match first so BLE mesh transfers need zero internet.
    final exact = _findExactSubset(mintProofs, amountSats);
    if (exact != null) {
      for (final p in exact) {
        _proofs.remove(p);
      }
      final encoded = preferV4
          ? encodeCashuB(mintUrl: targetMint, proofs: exact, memo: memo)
          : encodeCashuA(mintUrl: targetMint, proofs: exact, memo: memo);
      return CashuToken(
        rawToken: encoded,
        version: preferV4 ? 'B' : 'A',
        mintUrl: targetMint,
        unit: 'sat',
        proofs: exact,
        memo: memo,
      );
    }

    // Otherwise select minimal proofs >= amountSats and swap with mint for change.
    final selected = _selectMinimalCover(mintProofs, amountSats);
    final selectedTotal = selected.fold<int>(0, (s, p) => s + p.amount);
    final changeAmount = selectedTotal - amountSats;

    final (keysetId, pubKeysByAmount) = await _fetchActiveKeyset(targetMint);
    final sendAmounts = decomposeAmounts(amountSats);
    final changeAmounts = changeAmount > 0 ? decomposeAmounts(changeAmount) : <int>[];
    final sendOut = _createBlindedOutputs(keysetId: keysetId, amounts: sendAmounts);
    final changeOut = _createBlindedOutputs(
      keysetId: keysetId,
      amounts: changeAmounts,
    );
    final allOut = <_BlindedOutput>[...sendOut, ...changeOut];

    final signatures = await _postSwap(
      mintUrl: targetMint,
      inputs: selected,
      outputs: allOut.map((o) => o.blindedJson).toList(growable: false),
    );
    if (signatures.length != allOut.length) {
      throw const FormatException('Mint swap returned incomplete signature list');
    }

    final unblindedAll = _unblindSignatures(
      outputs: allOut,
      signatures: signatures,
      pubKeysByAmount: pubKeysByAmount,
      mintUrl: targetMint,
      unit: 'sat',
    );

    final sendProofs = unblindedAll.sublist(0, sendOut.length);
    final changeProofs = unblindedAll.sublist(sendOut.length);

    for (final p in selected) {
      _proofs.remove(p);
    }
    _proofs.addAll(changeProofs);

    final encoded = preferV4
        ? encodeCashuB(mintUrl: targetMint, proofs: sendProofs, memo: memo)
        : encodeCashuA(mintUrl: targetMint, proofs: sendProofs, memo: memo);
    return CashuToken(
      rawToken: encoded,
      version: preferV4 ? 'B' : 'A',
      mintUrl: targetMint,
      unit: 'sat',
      proofs: sendProofs,
      memo: memo,
    );
  }

  /// Checks NUT-07 proof spendability at the token's Mint (`UNSPENT` / `SPENT`).
  Future<bool> areProofsUnspent(CashuToken token) async {
    final mintUri = RemoteUrlSecurity.validateHttpsUrl(
      token.mintUrl,
      allowLocalhostForTest: _allowLocalhostForTest,
    );
    await RemoteUrlSecurity.verifyDirectDnsTarget(
      mintUri,
      routedOverTor: _routedOverTor,
      allowLocalhostForTest: _allowLocalhostForTest,
    );

    final ys = token.proofs
        .map((p) => hex.encode(hashToCurve(utf8.encode(p.secret)).getEncoded(true)))
        .toList(growable: false);
    final resp = await _postJson(
      '${token.mintUrl.replaceAll(RegExp(r'/+$'), '')}/v1/checkstate',
      <String, dynamic>{'Ys': ys},
    );
    final states = resp['states'] as List<dynamic>? ?? const <dynamic>[];
    if (states.length != ys.length) return false;
    return states.every(
      (s) => (s as Map<String, dynamic>)['state']?.toString() == 'UNSPENT',
    );
  }

  /// Seeds wallet proofs (or restores serialized JSON) for tests and vault restore.
  void seedProofsForTest(Iterable<CashuProof> proofs) {
    _proofs.addAll(proofs);
  }

  String exportVaultJson() => jsonEncode(<String, dynamic>{
    'v': 1,
    'mintUrl': _preferredMintUrl,
    'proofs': _proofs.map((p) => p.toStorageJson()).toList(growable: false),
    'claimed': _claimedDigests.toList(growable: false),
  });

  void loadFromVaultJson(String rawJson) {
    try {
      final map = jsonDecode(rawJson) as Map<String, dynamic>;
      if ((map['v'] as num?)?.toInt() != 1) return;
      final savedMint = map['mintUrl'] as String?;
      if (savedMint != null && savedMint.isNotEmpty) {
        _preferredMintUrl = savedMint;
      }
      _proofs.clear();
      final list = map['proofs'] as List<dynamic>? ?? const <dynamic>[];
      for (final item in list) {
        if (item is Map) {
          final p = CashuProof.tryFromJson(
            item.cast<String, dynamic>(),
            fallbackMintUrl: _preferredMintUrl,
          );
          if (p != null) _proofs.add(p);
        }
      }
      _claimedDigests
        ..clear()
        ..addAll(
          (map['claimed'] as List<dynamic>? ?? const <dynamic>[])
              .map((e) => e.toString()),
        );
    } catch (_) {
      // Ignore corrupt stored state
    }
  }

  /// Clears all eCash bearer proofs and claimed digests from memory.
  void wipe() {
    _proofs.clear();
    _claimedDigests.clear();
    _preferredMintUrl = defaultMintUrl;
  }

  /// Decomposes [amount] into sorted ascending power-of-2 denominations (`1, 2, 4, ...`).
  static List<int> decomposeAmounts(int amount) {
    final out = <int>[];
    var rem = amount;
    var bit = 0;
    while (rem > 0) {
      if ((rem & 1) != 0) {
        out.add(1 << bit);
      }
      rem >>= 1;
      bit++;
    }
    return out;
  }

  /// NUT-00 secp256k1 `hash_to_curve` specification.
  static pc.ECPoint hashToCurve(List<int> secretBytes) {
    const domain = 'Secp256k1_HashToCurve_Cashu_';
    final msgHash = dart_crypto.sha256
        .convert(<int>[...utf8.encode(domain), ...secretBytes])
        .bytes;

    for (var counter = 0; counter < 65536; counter++) {
      final counterBytes = Uint8List(4)
        ..buffer.asByteData().setUint32(0, counter, Endian.little);
      final candidate = dart_crypto.sha256
          .convert(<int>[...msgHash, ...counterBytes])
          .bytes;
      try {
        final compressed = Uint8List.fromList(<int>[0x02, ...candidate]);
        final pt = _secp256k1.curve.decodePoint(compressed);
        if (pt != null && !pt.isInfinity) {
          return pt;
        }
      } catch (_) {
        // Retry with incremented counter until compressed X lies on curve.
      }
    }
    throw StateError('hashToCurve exhausted search limit');
  }

  String _chooseBestMint(int amountSats) {
    final totals = balanceByMint;
    if ((totals[_preferredMintUrl] ?? 0) >= amountSats) {
      return _preferredMintUrl;
    }
    for (final entry in totals.entries) {
      if (entry.value >= amountSats) return entry.key;
    }
    return _preferredMintUrl;
  }

  static List<CashuProof>? _findExactSubset(
    List<CashuProof> available,
    int target,
  ) {
    final sorted = List<CashuProof>.from(available)
      ..sort((a, b) => b.amount.compareTo(a.amount));
    final picked = <CashuProof>[];

    bool dfs(int index, int rem) {
      if (rem == 0) return true;
      if (rem < 0 || index >= sorted.length) return false;
      final item = sorted[index];
      if (item.amount <= rem) {
        picked.add(item);
        if (dfs(index + 1, rem - item.amount)) return true;
        picked.removeLast();
      }
      return dfs(index + 1, rem);
    }

    return dfs(0, target) ? picked : null;
  }

  static List<CashuProof> _selectMinimalCover(
    List<CashuProof> available,
    int target,
  ) {
    final sorted = List<CashuProof>.from(available)
      ..sort((a, b) => b.amount.compareTo(a.amount));
    final picked = <CashuProof>[];
    var sum = 0;
    for (final p in sorted) {
      picked.add(p);
      sum += p.amount;
      if (sum >= target) break;
    }
    return picked;
  }

  Future<(String, Map<int, pc.ECPoint>)> _fetchActiveKeyset(
    String mintUrl, {
    String unit = 'sat',
  }) async {
    final base = mintUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final keysetsResp = await _getJson('$base/v1/keysets');
    final keysets = keysetsResp['keysets'] as List<dynamic>? ?? const <dynamic>[];
    String? activeId;
    for (final item in keysets) {
      if (item is Map<String, dynamic>) {
        final active = item['active'] as bool? ?? false;
        final itemUnit = item['unit'] as String? ?? 'sat';
        if (active && itemUnit == unit) {
          activeId = item['id'] as String?;
          break;
        }
      }
    }
    if (activeId == null || activeId.isEmpty) {
      throw StateError('Mint $base has no active keyset for unit "$unit"');
    }

    final keysResp = await _getJson('$base/v1/keys/$activeId');
    final keysetsArr = keysResp['keysets'] as List<dynamic>? ?? const <dynamic>[];
    if (keysetsArr.isEmpty) {
      throw StateError('Mint $base returned empty keys for keyset $activeId');
    }
    final rawKeys =
        ((keysetsArr.first as Map<String, dynamic>)['keys'] as Map<String, dynamic>);
    final pubKeys = <int, pc.ECPoint>{};
    for (final entry in rawKeys.entries) {
      final amt = int.tryParse(entry.key);
      final ptHex = entry.value.toString();
      if (amt != null && ptHex.length >= 66) {
        final pt = _secp256k1.curve.decodePoint(Uint8List.fromList(hex.decode(ptHex)));
        if (pt != null) pubKeys[amt] = pt;
      }
    }
    return (activeId, pubKeys);
  }

  List<_BlindedOutput> _createBlindedOutputs({
    required String keysetId,
    required List<int> amounts,
  }) {
    final outputs = <_BlindedOutput>[];
    for (final amt in amounts) {
      final secretBytes = Uint8List.fromList(
        List<int>.generate(32, (_) => _rng.nextInt(256)),
      );
      final secretStr = hex.encode(secretBytes);
      final y = hashToCurve(utf8.encode(secretStr));
      final r = _randomScalar(_secp256k1.n);
      final rG = (_secp256k1.G * r)!;
      final bPrime = (y + rG)!;
      final bPrimeHex = hex.encode(bPrime.getEncoded(true));
      outputs.add(
        _BlindedOutput(
          id: keysetId,
          amount: amt,
          secret: secretStr,
          blindingFactor: r,
          bPrimeHex: bPrimeHex,
        ),
      );
    }
    return outputs;
  }

  List<CashuProof> _unblindSignatures({
    required List<_BlindedOutput> outputs,
    required List<Map<String, dynamic>> signatures,
    required Map<int, pc.ECPoint> pubKeysByAmount,
    required String mintUrl,
    required String unit,
  }) {
    final outProofs = <CashuProof>[];
    for (var i = 0; i < outputs.length; i++) {
      final out = outputs[i];
      final sig = signatures[i];
      final cPrimeHex = (sig['C_'] ?? sig['c_'] ?? '').toString();
      final kMint = pubKeysByAmount[out.amount];
      if (cPrimeHex.length < 66 || kMint == null) {
        throw FormatException('Missing mint pubkey/signature for ${out.amount}');
      }
      final cPrime = _secp256k1.curve.decodePoint(
        Uint8List.fromList(hex.decode(cPrimeHex)),
      )!;
      final rK = (kMint * out.blindingFactor)!;
      final negRK = -rK;
      final c = (cPrime + negRK)!;
      outProofs.add(
        CashuProof(
          id: out.id,
          amount: out.amount,
          secret: out.secret,
          cHex: hex.encode(c.getEncoded(true)),
          mintUrl: mintUrl.replaceAll(RegExp(r'/+$'), ''),
          unit: unit,
        ),
      );
    }
    return outProofs;
  }

  Future<List<Map<String, dynamic>>> _postSwap({
    required String mintUrl,
    required List<CashuProof> inputs,
    required List<Map<String, dynamic>> outputs,
  }) async {
    final base = mintUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final resp = await _postJson('$base/v1/swap', <String, dynamic>{
      'inputs': inputs.map((p) => p.toMintJson()).toList(growable: false),
      'outputs': outputs,
    });
    final rawSigs = resp['signatures'] as List<dynamic>? ?? const <dynamic>[];
    return rawSigs.cast<Map<String, dynamic>>();
  }

  Future<Map<String, dynamic>> _getJson(String url) async {
    final uri = RemoteUrlSecurity.validateHttpsUrl(
      url,
      allowLocalhostForTest: _allowLocalhostForTest,
    );
    final client = await _openClient();
    try {
      final req = await client.getUrl(uri).timeout(const Duration(seconds: 15));
      final resp = await req.close().timeout(const Duration(seconds: 20));
      final body = await _readBoundedUtf8(resp);
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw HttpException('Mint GET ${resp.statusCode}: $body', uri: uri);
      }
      return (jsonDecode(body) as Map).cast<String, dynamic>();
    } finally {
      client.close(force: true);
    }
  }

  Future<Map<String, dynamic>> _postJson(
    String url,
    Map<String, dynamic> payload,
  ) async {
    final uri = RemoteUrlSecurity.validateHttpsUrl(
      url,
      allowLocalhostForTest: _allowLocalhostForTest,
    );
    final client = await _openClient();
    try {
      final req = await client.postUrl(uri).timeout(const Duration(seconds: 15));
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(payload));
      final resp = await req.close().timeout(const Duration(seconds: 25));
      final body = await _readBoundedUtf8(resp);
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw HttpException('Mint POST ${resp.statusCode}: $body', uri: uri);
      }
      return (jsonDecode(body) as Map).cast<String, dynamic>();
    } finally {
      client.close(force: true);
    }
  }

  Future<HttpClient> _openClient() async {
    if (_httpClientFactory != null) return _httpClientFactory();
    return HttpClient()..connectionTimeout = const Duration(seconds: 15);
  }

  static Future<String> _readBoundedUtf8(HttpClientResponse resp) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in resp) {
      if (builder.length + chunk.length > 512 * 1024) {
        throw const FormatException('Mint JSON response exceeds 512 KB cap');
      }
      builder.add(chunk);
    }
    return utf8.decode(builder.takeBytes());
  }

  static BigInt _bytesToBigInt(Uint8List bytes) {
    var result = BigInt.zero;
    for (final b in bytes) {
      result = (result << 8) | BigInt.from(b);
    }
    return result;
  }

  static BigInt _randomScalar(BigInt n) {
    while (true) {
      final bytes = Uint8List.fromList(
        List<int>.generate(32, (_) => _rng.nextInt(256)),
      );
      final k = _bytesToBigInt(bytes);
      if (k > BigInt.zero && k < n) return k;
    }
  }

  static CashuToken? _decodeCashuA(String raw) {
    try {
      final normalized = _normalizeBase64(raw.substring(6));
      final jsonStr = utf8.decode(base64Url.decode(normalized));
      final map = jsonDecode(jsonStr) as Map<String, dynamic>;
      final tokenList = map['token'] as List<dynamic>? ?? const <dynamic>[];
      final unit = map['unit'] as String? ?? 'sat';
      final memo = map['memo'] as String?;
      final allProofs = <CashuProof>[];
      String? primaryMint;
      for (final entry in tokenList) {
        if (entry is Map<String, dynamic>) {
          final mint = entry['mint'] as String?;
          if (mint == null || mint.isEmpty) continue;
          primaryMint ??= mint;
          final rawProofs =
              entry['proofs'] as List<dynamic>? ?? const <dynamic>[];
          for (final rp in rawProofs) {
            if (rp is Map<String, dynamic>) {
              final proof = CashuProof.tryFromJson(
                rp,
                fallbackMintUrl: mint,
                fallbackUnit: unit,
              );
              if (proof != null) allProofs.add(proof);
            }
          }
        }
      }
      if (primaryMint == null || allProofs.isEmpty) return null;
      return CashuToken(
        rawToken: raw,
        version: 'A',
        mintUrl: primaryMint,
        unit: unit,
        proofs: allProofs,
        memo: memo,
      );
    } catch (_) {
      return null;
    }
  }

  static CashuToken? _decodeCashuB(String raw) {
    try {
      final normalized = _normalizeBase64(raw.substring(6));
      final cborBytes = Uint8List.fromList(base64Url.decode(normalized));
      final decoded = _CborCodec.decode(cborBytes);
      if (decoded is! Map) return null;
      final mintUrl = decoded['m']?.toString() ?? '';
      final unit = decoded['u']?.toString() ?? 'sat';
      final memo = decoded['d']?.toString();
      final groups = decoded['t'] as List<dynamic>? ?? const <dynamic>[];
      final proofs = <CashuProof>[];

      for (final g in groups) {
        if (g is! Map) continue;
        final rawId = g['i'];
        final idHex = rawId is Uint8List
            ? hex.encode(rawId)
            : rawId is List<int>
                ? hex.encode(rawId)
                : rawId?.toString() ?? '';
        final rawProofs = g['p'] as List<dynamic>? ?? const <dynamic>[];
        for (final p in rawProofs) {
          if (p is! Map) continue;
          final amt = (p['a'] as num?)?.toInt() ?? 0;
          final secret = p['s']?.toString() ?? '';
          final rawC = p['c'];
          final cHex = rawC is Uint8List
              ? hex.encode(rawC)
              : rawC is List<int>
                  ? hex.encode(rawC)
                  : rawC?.toString() ?? '';
          if (idHex.isEmpty || amt <= 0 || secret.isEmpty || cHex.length < 66) {
            continue;
          }
          proofs.add(
            CashuProof(
              id: idHex,
              amount: amt,
              secret: secret,
              cHex: cHex,
              mintUrl: mintUrl,
              unit: unit,
            ),
          );
        }
      }

      if (mintUrl.isEmpty || proofs.isEmpty) return null;
      return CashuToken(
        rawToken: raw,
        version: 'B',
        mintUrl: mintUrl,
        unit: unit,
        proofs: proofs,
        memo: memo,
      );
    } catch (_) {
      return null;
    }
  }

  static String _normalizeBase64(String b64) {
    final urlSafe = b64.replaceAll('+', '-').replaceAll('/', '_');
    final rem = urlSafe.length % 4;
    if (rem == 0) return urlSafe;
    return urlSafe + ('=' * (4 - rem));
  }

  static String _encodeBase64UrlNoPad(List<int> bytes) =>
      base64Url.encode(bytes).replaceAll('=', '');
}

class _BlindedOutput {
  const _BlindedOutput({
    required this.id,
    required this.amount,
    required this.secret,
    required this.blindingFactor,
    required this.bPrimeHex,
  });

  final String id;
  final int amount;
  final String secret;
  final BigInt blindingFactor;
  final String bPrimeHex;

  Map<String, dynamic> get blindedJson => <String, dynamic>{
    'id': id,
    'amount': amount,
    'B_': bPrimeHex,
  };
}

/// Minimal RFC 8949 CBOR encoder/decoder for NUT-00 `cashuB` v4 tokens.
abstract final class _CborCodec {
  static Uint8List encode(dynamic value) {
    final builder = BytesBuilder(copy: false);
    _writeValue(builder, value);
    return builder.takeBytes();
  }

  static void _writeValue(BytesBuilder out, dynamic v) {
    if (v == null) {
      out.addByte(0xf6);
    } else if (v is bool) {
      out.addByte(v ? 0xf5 : 0xf4);
    } else if (v is int) {
      if (v >= 0) {
        _writeHead(out, 0, v);
      } else {
        _writeHead(out, 1, -1 - v);
      }
    } else if (v is Uint8List) {
      _writeHead(out, 2, v.length);
      out.add(v);
    } else if (v is String) {
      final bytes = utf8.encode(v);
      _writeHead(out, 3, bytes.length);
      out.add(bytes);
    } else if (v is List) {
      _writeHead(out, 4, v.length);
      for (final item in v) {
        _writeValue(out, item);
      }
    } else if (v is Map) {
      _writeHead(out, 5, v.length);
      for (final entry in v.entries) {
        _writeValue(out, entry.key);
        _writeValue(out, entry.value);
      }
    } else {
      throw UnsupportedError('Unsupported CBOR type: ${v.runtimeType}');
    }
  }

  static void _writeHead(BytesBuilder out, int major, int arg) {
    final prefix = major << 5;
    if (arg < 24) {
      out.addByte(prefix | arg);
    } else if (arg <= 0xff) {
      out.addByte(prefix | 24);
      out.addByte(arg);
    } else if (arg <= 0xffff) {
      out.addByte(prefix | 25);
      out.addByte((arg >> 8) & 0xff);
      out.addByte(arg & 0xff);
    } else if (arg <= 0xffffffff) {
      out.addByte(prefix | 26);
      out.addByte((arg >> 24) & 0xff);
      out.addByte((arg >> 16) & 0xff);
      out.addByte((arg >> 8) & 0xff);
      out.addByte(arg & 0xff);
    } else {
      throw const FormatException('CBOR integer exceeds 32-bit bound');
    }
  }

  static dynamic decode(Uint8List bytes) {
    final reader = _CborReader(bytes);
    return reader.readValue();
  }
}

class _CborReader {
  _CborReader(this.bytes);

  final Uint8List bytes;
  int offset = 0;

  dynamic readValue() {
    if (offset >= bytes.length) {
      throw const FormatException('Unexpected end of CBOR');
    }
    final initial = bytes[offset++];
    final major = initial >> 5;
    final info = initial & 0x1f;
    final arg = _readArg(info);

    switch (major) {
      case 0:
        return arg;
      case 1:
        return -1 - arg;
      case 2:
        final end = offset + arg;
        if (end > bytes.length) throw const FormatException('Truncated CBOR bytes');
        final slice = Uint8List.sublistView(bytes, offset, end);
        offset = end;
        return slice;
      case 3:
        final end = offset + arg;
        if (end > bytes.length) throw const FormatException('Truncated CBOR text');
        final str = utf8.decode(Uint8List.sublistView(bytes, offset, end));
        offset = end;
        return str;
      case 4:
        final list = <dynamic>[];
        for (var i = 0; i < arg; i++) {
          list.add(readValue());
        }
        return list;
      case 5:
        final map = <dynamic, dynamic>{};
        for (var i = 0; i < arg; i++) {
          final k = readValue();
          final v = readValue();
          map[k] = v;
        }
        return map;
      case 7:
        if (info == 20) return false;
        if (info == 21) return true;
        if (info == 22 || info == 23) return null;
        return null;
      default:
        throw FormatException('Unsupported CBOR major type $major');
    }
  }

  int _readArg(int info) {
    if (info < 24) return info;
    if (info == 24) {
      return bytes[offset++];
    }
    if (info == 25) {
      final v = (bytes[offset] << 8) | bytes[offset + 1];
      offset += 2;
      return v;
    }
    if (info == 26) {
      final v = (bytes[offset] << 24) |
          (bytes[offset + 1] << 16) |
          (bytes[offset + 2] << 8) |
          bytes[offset + 3];
      offset += 4;
      return v;
    }
    throw FormatException('Unsupported CBOR additional info $info');
  }
}
