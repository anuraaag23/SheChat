import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:convert/convert.dart';
import 'package:crypto/crypto.dart' as dart_crypto;
import 'package:cryptography/cryptography.dart';

import 'nostr_client.dart';

/// Strict HTTPS & anti-SSRF validator for remote Blossom servers, download URLs,
/// and Cashu mint endpoints.
abstract final class RemoteUrlSecurity {
  /// Validates [rawUrl] as strict `https://` with no credentials, loopback,
  /// link-local (`169.254.0.0/16`), RFC1918 private, or CGNAT IP literals.
  /// Returns normalized [Uri] or throws [FormatException].
  static Uri validateHttpsUrl(
    String rawUrl, {
    bool allowLocalhostForTest = false,
  }) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('URL must not be empty');
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      throw const FormatException('Malformed remote URL');
    }
    if (allowLocalhostForTest &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        (uri.host == '127.0.0.1' || uri.host == 'localhost')) {
      return uri;
    }
    if (uri.scheme.toLowerCase() != 'https') {
      throw const FormatException('Only https:// remote servers are permitted');
    }
    if (uri.userInfo.isNotEmpty) {
      throw const FormatException('Credentials in URL are prohibited');
    }
    final hostLower = uri.host.toLowerCase();
    if (hostLower == 'localhost' ||
        hostLower.endsWith('.localhost') ||
        hostLower.endsWith('.local') ||
        hostLower.endsWith('.internal')) {
      throw const FormatException('Local/internal hostnames are blocked');
    }
    final ipLiteral = InternetAddress.tryParse(uri.host);
    if (ipLiteral != null && isDisallowedIp(ipLiteral)) {
      throw const FormatException('Private, loopback, or link-local IPs are blocked');
    }
    return uri;
  }

  /// Resolves [host] via system DNS when NOT routing through Tor, rejecting
  /// private/loopback/metadata IP targets before establishing a socket.
  static Future<void> verifyDirectDnsTarget(
    Uri uri, {
    bool routedOverTor = false,
    bool allowLocalhostForTest = false,
  }) async {
    if (routedOverTor || allowLocalhostForTest) return;
    final resolved = await InternetAddress.lookup(uri.host);
    if (resolved.isEmpty) {
      throw SocketException('Could not resolve ${uri.host}');
    }
    for (final addr in resolved) {
      if (isDisallowedIp(addr)) {
        throw FormatException('DNS for ${uri.host} resolved to disallowed IP');
      }
    }
  }

  static bool isDisallowedIp(InternetAddress addr) {
    if (addr.isLoopback || addr.isLinkLocal || addr.isMulticast) return true;
    final raw = addr.rawAddress;
    if (raw.length == 4) {
      final a = raw[0];
      final b = raw[1];
      if (a == 0) return true; // 0.0.0.0/8
      if (a == 10) return true; // RFC1918
      if (a == 127) return true; // loopback
      if (a == 169 && b == 254) return true; // link-local / cloud metadata
      if (a == 172 && b >= 16 && b <= 31) return true; // RFC1918
      if (a == 192 && b == 168) return true; // RFC1918
      if (a == 100 && b >= 64 && b <= 127) return true; // CGNAT 100.64/10
      if (a >= 224) return true; // multicast / reserved
      return false;
    }
    if (raw.length == 16) {
      final isAllZero = raw.every((b) => b == 0);
      if (isAllZero) return true;
      // IPv6 Unique Local (fc00::/7) and Link-Local (fe80::/10)
      if ((raw[0] & 0xfe) == 0xfc) return true;
      if (raw[0] == 0xfe && (raw[1] & 0xc0) == 0x80) return true;
      // IPv4-mapped ::ffff:x.x.x.x
      final isV4Mapped = raw.sublist(0, 10).every((b) => b == 0) &&
          raw[10] == 0xff &&
          raw[11] == 0xff;
      if (isV4Mapped) {
        final v4 = InternetAddress.fromRawAddress(
          Uint8List.fromList(raw.sublist(12, 16)),
        );
        return isDisallowedIp(v4);
      }
    }
    return false;
  }
}

/// Encrypted Blossom media descriptor embedded inside Nostr messages when
/// attachments exceed inline Nostr event limits (`<= 10 MB`).
class BlossomDescriptor {
  const BlossomDescriptor({
    required this.url,
    required this.sha256Hex,
    required this.keyBytes,
    required this.nonceBytes,
    required this.fileName,
    required this.mimeType,
    required this.plaintextSize,
  });

  static const String wirePrefix = 'shechat-blossom:v1:';
  static const int maxPlaintextBytes = 10 * 1024 * 1024; // 10 MB

  final String url;
  final String sha256Hex;
  final Uint8List keyBytes;
  final Uint8List nonceBytes;
  final String fileName;
  final String mimeType;
  final int plaintextSize;

  String encodeWire() {
    final map = <String, dynamic>{
      'v': 1,
      'u': url,
      's': sha256Hex,
      'k': base64Url.encode(keyBytes),
      'n': base64Url.encode(nonceBytes),
      'f': fileName,
      'm': mimeType,
      'sz': plaintextSize,
    };
    return '$wirePrefix${base64Url.encode(utf8.encode(jsonEncode(map)))}';
  }

  static BlossomDescriptor? tryDecodeWire(String rawText) {
    final trimmed = rawText.trim();
    if (!trimmed.startsWith(wirePrefix)) return null;
    try {
      final b64 = trimmed.substring(wirePrefix.length);
      final jsonStr = utf8.decode(base64Url.decode(b64));
      final map = jsonDecode(jsonStr) as Map<String, dynamic>;
      if ((map['v'] as num?)?.toInt() != 1) return null;
      final url = map['u'] as String?;
      final shaHex = (map['s'] as String?)?.toLowerCase();
      final kStr = map['k'] as String?;
      final nStr = map['n'] as String?;
      final fStr = map['f'] as String?;
      final mStr = map['m'] as String?;
      final sz = (map['sz'] as num?)?.toInt();
      if (url == null ||
          shaHex == null ||
          shaHex.length != 64 ||
          kStr == null ||
          nStr == null ||
          fStr == null ||
          mStr == null ||
          sz == null ||
          sz <= 0 ||
          sz > maxPlaintextBytes) {
        return null;
      }
      final key = Uint8List.fromList(base64Url.decode(kStr));
      final nonce = Uint8List.fromList(base64Url.decode(nStr));
      if (key.length != 32 || nonce.length != 12) return null;
      return BlossomDescriptor(
        url: url,
        sha256Hex: shaHex,
        keyBytes: key,
        nonceBytes: nonce,
        fileName: fStr,
        mimeType: mStr,
        plaintextSize: sz,
      );
    } catch (_) {
      return null;
    }
  }
}

/// BUD-01 / BUD-02 Blossom encrypted blob client (`AES-256-GCM` + Nostr `kind: 24242` auth).
class BlossomClient {
  BlossomClient({
    this._httpClientFactory,
    this._allowLocalhostForTest = false,
  });

  static const String defaultServerUrl = 'https://blossom.primal.net';
  static const int maxEncryptedBytes =
      BlossomDescriptor.maxPlaintextBytes + 1024;

  static final AesGcm _aesGcm = AesGcm.with256bits();
  static final Random _rng = Random.secure();

  final Future<HttpClient> Function()? _httpClientFactory;
  final bool _allowLocalhostForTest;

  /// Encrypts [plaintextBytes] with a fresh 256-bit AES-GCM key and uploads the
  /// ciphertext blob to `[serverUrl]/upload` signed by Nostr `kind: 24242` auth.
  Future<BlossomDescriptor> uploadEncryptedBlob({
    required String serverUrl,
    required String nostrPrivateKeyHex,
    required Uint8List plaintextBytes,
    required String fileName,
    required String mimeType,
    bool routedOverTor = false,
  }) async {
    if (plaintextBytes.isEmpty) {
      throw const FormatException('Cannot upload empty file');
    }
    if (plaintextBytes.length > BlossomDescriptor.maxPlaintextBytes) {
      throw const FormatException('Media exceeds 10 MB Blossom limit');
    }

    final baseUri = RemoteUrlSecurity.validateHttpsUrl(
      serverUrl,
      allowLocalhostForTest: _allowLocalhostForTest,
    );
    await RemoteUrlSecurity.verifyDirectDnsTarget(
      baseUri,
      routedOverTor: routedOverTor,
      allowLocalhostForTest: _allowLocalhostForTest,
    );

    final keyBytes = Uint8List.fromList(
      List<int>.generate(32, (_) => _rng.nextInt(256)),
    );
    final nonceBytes = Uint8List.fromList(
      List<int>.generate(12, (_) => _rng.nextInt(256)),
    );
    final secretBox = await _aesGcm.encrypt(
      plaintextBytes,
      secretKey: SecretKey(keyBytes),
      nonce: nonceBytes,
    );
    // Stored blob layout: cipherText || mac(16 bytes)
    final blob = Uint8List.fromList(<int>[
      ...secretBox.cipherText,
      ...secretBox.mac.bytes,
    ]);
    final blobSha256 = hex.encode(dart_crypto.sha256.convert(blob).bytes);

    final expSec = (DateTime.now().millisecondsSinceEpoch ~/ 1000) + 300;
    final authEvent = NostrEvent.createSigned(
      privateKeyHex: nostrPrivateKeyHex,
      kind: 24242,
      tags: <List<String>>[
        const <String>['t', 'upload'],
        <String>['x', blobSha256],
        <String>['expiration', expSec.toString()],
      ],
      content: 'Upload encrypted SheChat media ($blobSha256)',
    );
    final authHeader =
        'Nostr ${base64Encode(utf8.encode(jsonEncode(authEvent.toJson())))}';

    final normalizedBase = serverUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final uploadUri = RemoteUrlSecurity.validateHttpsUrl(
      '$normalizedBase/upload',
      allowLocalhostForTest: _allowLocalhostForTest,
    );

    final client = await _openClient();
    try {
      final request = await client
          .putUrl(uploadUri)
          .timeout(const Duration(seconds: 20));
      request.headers.set(HttpHeaders.authorizationHeader, authHeader);
      request.headers.set(HttpHeaders.contentTypeHeader, 'application/octet-stream');
      request.contentLength = blob.length;
      request.add(blob);

      final response = await request
          .close()
          .timeout(const Duration(seconds: 45));
      final respBytes = await _readBoundedBytes(response, maxBytes: 128 * 1024);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final msg = utf8.decode(respBytes, allowMalformed: true).trim();
        throw HttpException(
          'Blossom upload failed (${response.statusCode}): $msg',
          uri: uploadUri,
        );
      }

      var finalUrl = '$normalizedBase/$blobSha256';
      if (respBytes.isNotEmpty) {
        try {
          final parsed = jsonDecode(utf8.decode(respBytes)) as Map<String, dynamic>;
          final returnedUrl = parsed['url'] as String?;
          if (returnedUrl != null && returnedUrl.isNotEmpty) {
            RemoteUrlSecurity.validateHttpsUrl(
              returnedUrl,
              allowLocalhostForTest: _allowLocalhostForTest,
            );
            finalUrl = returnedUrl;
          }
        } catch (_) {
          // Keep canonical <server>/<sha256> when server omits JSON url
        }
      }

      return BlossomDescriptor(
        url: finalUrl,
        sha256Hex: blobSha256,
        keyBytes: keyBytes,
        nonceBytes: nonceBytes,
        fileName: fileName,
        mimeType: mimeType,
        plaintextSize: plaintextBytes.length,
      );
    } finally {
      client.close(force: true);
    }
  }

  /// Downloads, verifies SHA-256 integrity, and AES-256-GCM decrypts [descriptor].
  Future<Uint8List> downloadAndDecrypt(
    BlossomDescriptor descriptor, {
    bool routedOverTor = false,
  }) async {
    final downloadUri = RemoteUrlSecurity.validateHttpsUrl(
      descriptor.url,
      allowLocalhostForTest: _allowLocalhostForTest,
    );
    await RemoteUrlSecurity.verifyDirectDnsTarget(
      downloadUri,
      routedOverTor: routedOverTor,
      allowLocalhostForTest: _allowLocalhostForTest,
    );

    final client = await _openClient();
    try {
      final request = await client
          .getUrl(downloadUri)
          .timeout(const Duration(seconds: 20));
      final response = await request
          .close()
          .timeout(const Duration(seconds: 45));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw HttpException(
          'Blossom download failed (${response.statusCode})',
          uri: downloadUri,
        );
      }
      if (response.contentLength > maxEncryptedBytes) {
        throw const FormatException('Blossom object exceeds 10 MB size ceiling');
      }

      final blob = await _readBoundedBytes(
        response,
        maxBytes: maxEncryptedBytes,
      );
      if (blob.length <= 16) {
        throw const FormatException('Corrupt Blossom ciphertext');
      }

      final actualSha = hex.encode(dart_crypto.sha256.convert(blob).bytes);
      if (actualSha != descriptor.sha256Hex.toLowerCase()) {
        throw const FormatException('Blossom SHA-256 integrity mismatch');
      }

      final cipherText = blob.sublist(0, blob.length - 16);
      final mac = Mac(blob.sublist(blob.length - 16));
      final plain = await _aesGcm.decrypt(
        SecretBox(cipherText, nonce: descriptor.nonceBytes, mac: mac),
        secretKey: SecretKey(descriptor.keyBytes),
      );
      return Uint8List.fromList(plain);
    } finally {
      client.close(force: true);
    }
  }

  Future<HttpClient> _openClient() async {
    if (_httpClientFactory != null) {
      return _httpClientFactory();
    }
    return HttpClient()..connectionTimeout = const Duration(seconds: 15);
  }

  static Future<Uint8List> _readBoundedBytes(
    HttpClientResponse response, {
    required int maxBytes,
  }) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response) {
      if (builder.length + chunk.length > maxBytes) {
        throw const FormatException('Remote payload exceeds maximum byte limit');
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  }
}
