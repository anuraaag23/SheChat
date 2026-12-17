import 'dart:convert';
import 'dart:io' show ZLibCodec;
import 'dart:math';
import 'dart:typed_data';

/// Wire-compatible BLE Mesh GATT Service UUID.
const String kMeshServiceUuid = 'F47B5E2D-4A9E-4C5A-9B3F-8E1D2C3A4B5C';

/// Wire-compatible single GATT Characteristic UUID (Read/Write/WriteNoResponse/Notify).
const String kMeshCharacteristicUuid =
    'A1B2C3D4-E5F6-4A5B-8C9D-0E1F2A3B4C5D';

/// Standard Bluetooth Client Characteristic Configuration Descriptor (CCCD).
const String kMeshDescriptorUuid = '00002902-0000-1000-8000-00805f9b34fb';

/// Binary mesh protocol constants (`BinaryProtocol` v1 & v2 wire compatibility).
const int kMeshProtocolVersion = 1;
const int kMeshProtocolVersionV2 = 2;
const int kHeaderSizeV1 = 14;
const int kHeaderSizeV2 = 16;
const int kSenderIdBytes = 8;
const int kRecipientIdBytes = 8;
const int kSignatureBytes = 64;
const int kMaxPayloadLength = 10 * 1024 * 1024;
const int kMaxPacketWireBytes = kMaxPayloadLength + 2048;
const int kCompressionThresholdBytes = 100;
const int kMaxDeflateRatio = 100;
const int kFragmentSizeThreshold = 512;
const int kMaxFragmentSize = 469;
const int kFragmentHeaderSize = 13;
const int kFragmentTimeoutMs = 120000;
const int kMaxFragmentsPerId = 4096;
const int kMaxFragmentTotalBytes = 4 * 1024 * 1024;
const int kMaxSourceRouteHops = 255;

/// Official PKCS#7 padding bucket targets.
const List<int> kPaddingStrideBuckets = <int>[256, 512, 1024, 2048];

/// Special 8-byte broadcast recipient sentinel (`0xFF` * 8).
final Uint8List kBroadcastRecipientBytes = Uint8List.fromList(
  List<int>.filled(8, 0xFF),
);

bool isBroadcastRecipient(Uint8List? recipientId) {
  if (recipientId == null || recipientId.length != 8) return false;
  for (final b in recipientId) {
    if (b != 0xFF) return false;
  }
  return true;
}

class PacketFormatException implements Exception {
  const PacketFormatException(this.message);
  final String message;

  @override
  String toString() => 'PacketFormatException: $message';
}

/// Wire `MessageType` codes for encrypted BLE mesh frames.
enum PacketType {
  announce(0x01),
  publicChannel(0x02),
  leave(0x03),
  noiseHandshake(0x10),
  noiseEncrypted(0x11),
  fragment(0x20),
  requestSync(0x21),
  fileTransfer(0x22),
  voiceFrame(0x29),
  // SheChat extension for asynchronous store-and-forward offline courier mail.
  courierEnvelope(0xF1),
  deliveryAck(0xF2),
  presencePing(0xF3),
  directRoute(0xF4);

  const PacketType(this.code);
  final int code;

  /// Alias matching official Kotlin/Swift naming (`MessageType.MESSAGE = 0x02`).
  static const PacketType message = publicChannel;

  static PacketType fromCode(int code) {
    for (final value in PacketType.values) {
      if (value.code == code) return value;
    }
    throw PacketFormatException(
      'Unknown packet type: 0x${code.toRadixString(16)}',
    );
  }

  /// Official per-type ceiling before decompression or buffer allocation.
  int get maxPayloadBytes {
    switch (this) {
      case PacketType.announce:
        return 64 * 1024;
      case PacketType.publicChannel:
      case PacketType.leave:
      case PacketType.noiseHandshake:
        return 65535;
      case PacketType.noiseEncrypted:
        return 2 * 1024 * 1024;
      case PacketType.fragment:
        return 32768;
      case PacketType.requestSync:
        return 16384;
      case PacketType.fileTransfer:
      case PacketType.courierEnvelope:
        return kMaxPayloadLength;
      case PacketType.voiceFrame:
        return 8192;
      case PacketType.deliveryAck:
      case PacketType.presencePing:
      case PacketType.directRoute:
        return 65535;
    }
  }

  /// Matches `BLEPacketPaddingPolicy.shouldPadForBLE`: pad Noise frames only.
  bool get shouldPadForBle =>
      this == PacketType.noiseEncrypted || this == PacketType.noiseHandshake;
}

abstract final class PacketFlags {
  static const int hasRecipient = 0x01;
  static const int hasSignature = 0x02;
  static const int isCompressed = 0x04;
  static const int hasSourceRoute = 0x08;
  static const int allowedMask =
      hasRecipient | hasSignature | isCompressed | hasSourceRoute;
}

/// Preserves exact compressed/uncompressed wire payload bytes across relay
/// TTL decrements so originator Ed25519 signatures remain verifiable even if
/// deflate encoders differ slightly across platforms.
class WirePayload {
  WirePayload({
    required Uint8List bytes,
    required this.compressed,
    required Uint8List forPayload,
  }) : bytes = Uint8List.fromList(bytes),
       forPayload = Uint8List.fromList(forPayload);

  final Uint8List bytes;
  final bool compressed;
  final Uint8List forPayload;

  bool matchesPayload(Uint8List candidate) {
    if (candidate.length != forPayload.length) return false;
    for (var i = 0; i < candidate.length; i++) {
      if (candidate[i] != forPayload[i]) return false;
    }
    return true;
  }
}

/// Official `CompressionUtil` (raw DEFLATE, `nowrap = true`, no zlib header).
abstract final class CompressionUtil {
  static final ZLibCodec _rawDeflate = ZLibCodec(raw: true);

  static bool shouldCompress(Uint8List data) {
    if (data.length < kCompressionThresholdBytes) return false;
    final sampleLen = min(data.length, 256);
    final seen = Uint8List(256);
    var unique = 0;
    for (var i = 0; i < sampleLen; i++) {
      final b = data[i];
      if (seen[b] == 0) {
        seen[b] = 1;
        unique++;
      }
    }
    return (unique / sampleLen) < 0.9;
  }

  static Uint8List? compress(Uint8List data) {
    if (data.isEmpty) return null;
    final encoded = Uint8List.fromList(_rawDeflate.encode(data));
    if (encoded.length >= data.length) return null;
    return encoded;
  }

  static Uint8List? decompress(Uint8List compressed, int expectedSize) {
    if (expectedSize <= 0 || expectedSize > kMaxPayloadLength) return null;
    if (compressed.isEmpty) return null;
    if (expectedSize > compressed.length * kMaxDeflateRatio) return null;
    try {
      final decoded = Uint8List.fromList(_rawDeflate.decode(compressed));
      if (decoded.length != expectedSize) return null;
      return decoded;
    } catch (_) {
      return null;
    }
  }
}

/// Bounds-checked `MeshPacket` (`BinaryProtocol` v1 & v2) binary frame codec.
class MeshPacket {
  MeshPacket({
    this.version = kMeshProtocolVersion,
    required this.type,
    required this.ttl,
    required this.timestampMs,
    required Uint8List senderId,
    Uint8List? recipientId,
    List<Uint8List>? sourceRoute,
    required Uint8List payload,
    this.isPadded = false,
    Uint8List? signature,
    this.wirePayload,
  }) : senderId = Uint8List.fromList(senderId),
       recipientId = recipientId == null ? null : Uint8List.fromList(recipientId),
       sourceRoute = sourceRoute?.map((h) => Uint8List.fromList(h)).toList(),
       payload = Uint8List.fromList(payload),
       signature = signature == null ? null : Uint8List.fromList(signature) {
    if (version != kMeshProtocolVersion && version != kMeshProtocolVersionV2) {
      throw PacketFormatException('Unsupported protocol version: $version');
    }
    if (this.senderId.length != kSenderIdBytes) {
      throw PacketFormatException(
        'senderId must be $kSenderIdBytes bytes, got ${this.senderId.length}',
      );
    }
    if (this.recipientId != null && this.recipientId!.length != kRecipientIdBytes) {
      throw PacketFormatException(
        'recipientId must be $kRecipientIdBytes bytes, got ${this.recipientId!.length}',
      );
    }
    if (this.sourceRoute != null) {
      if (this.sourceRoute!.length > kMaxSourceRouteHops) {
        throw const PacketFormatException('Too many hops in sourceRoute');
      }
      for (final hop in this.sourceRoute!) {
        if (hop.length != kSenderIdBytes) {
          throw const PacketFormatException('Each sourceRoute hop must be 8 bytes');
        }
      }
    }
    if (this.payload.length > kMaxPayloadLength) {
      throw PacketFormatException(
        'Payload too large: ${this.payload.length} > $kMaxPayloadLength',
      );
    }
    if (this.signature != null && this.signature!.length != kSignatureBytes) {
      throw PacketFormatException(
        'Ed25519 signature must be $kSignatureBytes bytes, got ${this.signature!.length}',
      );
    }
  }

  final int version;
  final PacketType type;
  final int ttl;
  final int timestampMs;
  final Uint8List senderId;
  final Uint8List? recipientId;
  final List<Uint8List>? sourceRoute;
  final Uint8List payload;
  final bool isPadded;
  final Uint8List? signature;
  final WirePayload? wirePayload;

  /// Canonical byte buffer signed by Ed25519 (`ttl = 0`, `signature = null`,
  /// `padding = false`), preserving exact compressed wire payload if present.
  Uint8List signableBytes() {
    return MeshPacket(
      version: version,
      type: type,
      ttl: 0,
      timestampMs: timestampMs,
      senderId: senderId,
      recipientId: recipientId,
      sourceRoute: sourceRoute,
      payload: payload,
      isPadded: false,
      signature: null,
      wirePayload: wirePayload,
    ).encode(padding: false);
  }

  /// Encodes packet to official `BinaryProtocol` v1/v2 binary wire format.
  ///
  /// Uses PKCS#7 bucket padding when `padding ?? isPadded`.
  Uint8List encode({bool? padding}) {
    final usePadding = padding ?? isPadded;
    var activePayload = payload;
    int? originalSize;
    var compressed = false;

    final cachedWire = wirePayload;
    if (cachedWire != null && cachedWire.matchesPayload(payload)) {
      if (cachedWire.compressed) {
        activePayload = cachedWire.bytes;
        originalSize = payload.length;
        compressed = true;
      }
    } else if (CompressionUtil.shouldCompress(payload)) {
      final deflated = CompressionUtil.compress(payload);
      // Skip compression if the ratio approaches kMaxDeflateRatio so legitimate
      // highly-repetitive documents aren't rejected as zip bombs by receivers.
      if (deflated != null &&
          deflated.isNotEmpty &&
          payload.length <= deflated.length * (kMaxDeflateRatio - 5)) {
        activePayload = deflated;
        originalSize = payload.length;
        compressed = true;
      }
    }

    final activeRoute = sourceRoute != null && sourceRoute!.isNotEmpty
        ? sourceRoute
        : null;
    final needsV2ForSize =
        activePayload.length + (compressed ? 4 : 0) > 0xFFFF ||
        (originalSize ?? 0) > 0xFFFF;
    final effectiveVersion =
        (version >= kMeshProtocolVersionV2 ||
                activeRoute != null ||
                needsV2ForSize)
            ? kMeshProtocolVersionV2
            : kMeshProtocolVersion;
    final isV2 = effectiveVersion >= kMeshProtocolVersionV2;
    final headerSize = isV2 ? kHeaderSizeV2 : kHeaderSizeV1;
    final sizeFieldBytes = compressed ? (isV2 ? 4 : 2) : 0;
    final payloadDataSize = activePayload.length + sizeFieldBytes;
    if (!isV2 &&
        (payloadDataSize > 0xFFFF || (originalSize ?? 0) > 0xFFFF)) {
      throw PacketFormatException(
        'v1 packet payload exceeds 65535 bytes ($payloadDataSize)',
      );
    }

    final routeCount = isV2 ? (activeRoute?.length ?? 0) : 0;
    final routeBytes = routeCount > 0 ? 1 + (routeCount * kSenderIdBytes) : 0;
    final unpaddedSize =
        headerSize +
        kSenderIdBytes +
        (recipientId != null ? kRecipientIdBytes : 0) +
        routeBytes +
        payloadDataSize +
        (signature != null ? kSignatureBytes : 0);

    var finalSize = unpaddedSize;
    if (usePadding) {
      final optimal = optimalBlockSize(unpaddedSize);
      final padNeeded = optimal - unpaddedSize;
      if (padNeeded >= 1 && padNeeded <= 255) {
        finalSize = optimal;
      }
    }

    final out = Uint8List(finalSize);
    final view = ByteData.sublistView(out);
    var offset = 0;

    out[offset++] = effectiveVersion;
    out[offset++] = type.code & 0xFF;
    out[offset++] = ttl & 0xFF;

    view.setUint64(offset, timestampMs, Endian.big);
    offset += 8;

    var flags = 0;
    if (recipientId != null) flags |= PacketFlags.hasRecipient;
    if (signature != null) flags |= PacketFlags.hasSignature;
    if (compressed) flags |= PacketFlags.isCompressed;
    if (routeCount > 0) flags |= PacketFlags.hasSourceRoute;
    out[offset++] = flags;

    if (isV2) {
      view.setUint32(offset, payloadDataSize, Endian.big);
      offset += 4;
    } else {
      view.setUint16(offset, payloadDataSize, Endian.big);
      offset += 2;
    }

    out.setRange(offset, offset + kSenderIdBytes, senderId);
    offset += kSenderIdBytes;

    if (recipientId != null) {
      out.setRange(offset, offset + kRecipientIdBytes, recipientId!);
      offset += kRecipientIdBytes;
    }

    if (routeCount > 0 && activeRoute != null) {
      out[offset++] = routeCount;
      for (final hop in activeRoute) {
        out.setRange(offset, offset + kSenderIdBytes, hop);
        offset += kSenderIdBytes;
      }
    }

    if (compressed) {
      if (isV2) {
        view.setUint32(offset, originalSize!, Endian.big);
        offset += 4;
      } else {
        view.setUint16(offset, originalSize!, Endian.big);
        offset += 2;
      }
    }

    out.setRange(offset, offset + activePayload.length, activePayload);
    offset += activePayload.length;

    if (signature != null) {
      out.setRange(offset, offset + kSignatureBytes, signature!);
      offset += kSignatureBytes;
    }

    if (finalSize > offset) {
      final padByte = finalSize - offset;
      out.fillRange(offset, finalSize, padByte);
    }

    return out;
  }

  MeshPacket copyWith({
    int? version,
    int? ttl,
    Uint8List? signature,
    List<Uint8List>? sourceRoute,
    bool? isPadded,
    WirePayload? wirePayload,
  }) {
    return MeshPacket(
      version: version ?? this.version,
      type: type,
      ttl: ttl ?? this.ttl,
      timestampMs: timestampMs,
      senderId: senderId,
      recipientId: recipientId,
      sourceRoute: sourceRoute ?? this.sourceRoute,
      payload: payload,
      isPadded: isPadded ?? this.isPadded,
      signature: signature ?? this.signature,
      wirePayload: wirePayload ?? this.wirePayload,
    );
  }

  /// Decodes a packet (trying exact unpadded frame first, then PKCS#7 unpad).
  static MeshPacket decode(Uint8List raw) {
    if (raw.isEmpty) {
      throw const PacketFormatException('Empty packet');
    }
    if (raw.length > kMaxPacketWireBytes) {
      throw PacketFormatException(
        'Packet length ${raw.length} exceeds limit $kMaxPacketWireBytes',
      );
    }

    final direct = _tryDecodeCore(raw, wasPadded: false);
    if (direct != null) return direct.$1;

    final unpadded = _stripPkcs7Padding(raw);
    if (unpadded != null) {
      final inner = _tryDecodeCore(unpadded, wasPadded: true);
      if (inner != null) return inner.$1;
    }

    // Re-run to throw the exact structured PacketFormatException reason.
    return _decodeCoreStrict(unpadded ?? raw, wasPadded: unpadded != null);
  }

  static (MeshPacket, bool)? _tryDecodeCore(
    Uint8List raw, {
    required bool wasPadded,
  }) {
    try {
      return (_decodeCoreStrict(raw, wasPadded: wasPadded), true);
    } on PacketFormatException {
      return null;
    }
  }

  static MeshPacket _decodeCoreStrict(
    Uint8List raw, {
    required bool wasPadded,
  }) {
    const minBytes = kHeaderSizeV1 + kSenderIdBytes;
    if (raw.length < minBytes) {
      throw PacketFormatException(
        'Truncated packet header: ${raw.length} < $minBytes bytes',
      );
    }

    final view = ByteData.sublistView(raw);
    var offset = 0;

    final version = raw[offset++];
    if (version != kMeshProtocolVersion &&
        version != kMeshProtocolVersionV2) {
      throw PacketFormatException('Unsupported packet version: $version');
    }
    final isV2 = version >= kMeshProtocolVersionV2;
    final headerSize = isV2 ? kHeaderSizeV2 : kHeaderSizeV1;
    if (raw.length < headerSize + kSenderIdBytes) {
      throw PacketFormatException(
        'Truncated v$version packet header: ${raw.length}',
      );
    }

    final type = PacketType.fromCode(raw[offset++]);
    final ttl = raw[offset++];
    final timestampMs = view.getUint64(offset, Endian.big);
    offset += 8;

    final flags = raw[offset++];
    if ((flags & ~PacketFlags.allowedMask) != 0) {
      throw PacketFormatException(
        'Unknown reserved header flags: 0x${flags.toRadixString(16)}',
      );
    }
    final hasRecipient = (flags & PacketFlags.hasRecipient) != 0;
    final hasSignature = (flags & PacketFlags.hasSignature) != 0;
    final isCompressed = (flags & PacketFlags.isCompressed) != 0;
    final hasRouteFlag = (flags & PacketFlags.hasSourceRoute) != 0;
    if (!isV2 && hasRouteFlag) {
      throw const PacketFormatException('HAS_ROUTE flag invalid in v1 packet');
    }

    final payloadLength = isV2
        ? view.getUint32(offset, Endian.big)
        : view.getUint16(offset, Endian.big);
    offset += isV2 ? 4 : 2;

    if (payloadLength > kMaxPayloadLength) {
      throw PacketFormatException(
        'Payload length $payloadLength exceeds maximum allowed $kMaxPayloadLength',
      );
    }

    var minExpected =
        headerSize +
        kSenderIdBytes +
        (hasRecipient ? kRecipientIdBytes : 0) +
        (hasSignature ? kSignatureBytes : 0) +
        payloadLength;
    if (raw.length < minExpected) {
      throw PacketFormatException(
        'Packet too short for declared fields: ${raw.length} < $minExpected',
      );
    }

    final senderId = Uint8List.fromList(
      Uint8List.sublistView(raw, offset, offset + kSenderIdBytes),
    );
    offset += kSenderIdBytes;

    Uint8List? recipientId;
    if (hasRecipient) {
      recipientId = Uint8List.fromList(
        Uint8List.sublistView(raw, offset, offset + kRecipientIdBytes),
      );
      offset += kRecipientIdBytes;
    }

    List<Uint8List>? sourceRoute;
    if (hasRouteFlag) {
      if (offset + 1 > raw.length) {
        throw const PacketFormatException('Truncated route hop count');
      }
      final count = raw[offset++];
      if (count > 0) {
        final routeBytes = count * kSenderIdBytes;
        minExpected += 1 + routeBytes;
        if (raw.length < minExpected) {
          throw const PacketFormatException('Truncated sourceRoute hop list');
        }
        sourceRoute = List<Uint8List>.generate(count, (i) {
          final start = offset + (i * kSenderIdBytes);
          return Uint8List.fromList(
            Uint8List.sublistView(raw, start, start + kSenderIdBytes),
          );
        }, growable: false);
        offset += routeBytes;
      } else {
        minExpected += 1;
      }
    }

    if (offset + payloadLength + (hasSignature ? kSignatureBytes : 0) !=
        raw.length) {
      throw PacketFormatException(
        'Packet length mismatch: expected ${offset + payloadLength + (hasSignature ? kSignatureBytes : 0)} bytes, got ${raw.length}',
      );
    }

    final ceiling = type.maxPayloadBytes;
    Uint8List? rawCompressedCopy;
    late final Uint8List payload;
    if (isCompressed) {
      final sizeBytes = isV2 ? 4 : 2;
      if (payloadLength <= sizeBytes) {
        throw const PacketFormatException('Truncated compressed payload header');
      }
      final originalSize = isV2
          ? view.getUint32(offset, Endian.big)
          : view.getUint16(offset, Endian.big);
      offset += sizeBytes;
      if (originalSize <= 0 || originalSize > ceiling) {
        throw PacketFormatException(
          'Expanded payload size $originalSize outside allowed range 1..$ceiling',
        );
      }
      final compressedSize = payloadLength - sizeBytes;
      if (originalSize > compressedSize * kMaxDeflateRatio) {
        throw PacketFormatException(
          'Rejected compression bomb: $originalSize bytes from $compressedSize',
        );
      }
      final compressedSlice = Uint8List.sublistView(
        raw,
        offset,
        offset + compressedSize,
      );
      offset += compressedSize;
      rawCompressedCopy = Uint8List.fromList(compressedSlice);
      final expanded = CompressionUtil.decompress(
        rawCompressedCopy,
        originalSize,
      );
      if (expanded == null || expanded.length != originalSize) {
        throw const PacketFormatException('Raw deflate decompression failed');
      }
      payload = expanded;
    } else {
      if (payloadLength > ceiling) {
        throw PacketFormatException(
          'Payload for ${type.name} ($payloadLength bytes) exceeds cap $ceiling',
        );
      }
      payload = Uint8List.fromList(
        Uint8List.sublistView(raw, offset, offset + payloadLength),
      );
      offset += payloadLength;
    }

    Uint8List? signature;
    if (hasSignature) {
      signature = Uint8List.fromList(
        Uint8List.sublistView(raw, offset, offset + kSignatureBytes),
      );
      offset += kSignatureBytes;
    }

    return MeshPacket(
      version: version,
      type: type,
      ttl: ttl,
      timestampMs: timestampMs,
      senderId: senderId,
      recipientId: recipientId,
      sourceRoute: sourceRoute,
      payload: payload,
      isPadded: wasPadded,
      signature: signature,
      wirePayload: WirePayload(
        bytes: rawCompressedCopy ?? payload,
        compressed: rawCompressedCopy != null,
        forPayload: payload,
      ),
    );
  }

  /// Official `MessagePadding.optimalBlockSize`: smallest block >= dataLen + 16.
  static int optimalBlockSize(int dataLength) {
    final totalSize = dataLength + 16;
    for (final blockSize in kPaddingStrideBuckets) {
      if (totalSize <= blockSize) return blockSize;
    }
    return dataLength;
  }

  /// Official PKCS#7 padding onto [targetSize] when `padLength` is `1..255`.
  static Uint8List padToBucket(Uint8List data, {int? targetSize}) {
    final target = targetSize ?? optimalBlockSize(data.length);
    final padLength = target - data.length;
    if (padLength < 1 || padLength > 255) {
      return Uint8List.fromList(data);
    }
    final out = Uint8List(target);
    out.setRange(0, data.length, data);
    out.fillRange(data.length, target, padLength);
    return out;
  }

  /// Strict PKCS#7 unpadding (throws [PacketFormatException] if invalid padding).
  static Uint8List unpadFromBucket(Uint8List padded) {
    final stripped = _stripPkcs7Padding(padded);
    if (stripped == null) {
      throw PacketFormatException(
        'Invalid PKCS#7 bucket padding (length=${padded.length})',
      );
    }
    return stripped;
  }

  static Uint8List? _stripPkcs7Padding(Uint8List data) {
    if (data.isEmpty) return null;
    final padLength = data.last;
    if (padLength < 1 || padLength > 255 || padLength > data.length) {
      return null;
    }
    final start = data.length - padLength;
    for (var i = start; i < data.length; i++) {
      if (data[i] != padLength) return null;
    }
    return Uint8List.fromList(Uint8List.sublistView(data, 0, start));
  }
}

/// Official `NoisePayloadType` byte codes inside `MessageType.NOISE_ENCRYPTED`.
enum NoisePayloadType {
  privateMessage(0x01),
  readReceipt(0x02),
  delivered(0x03),
  voiceFrame(0x08),
  verifyChallenge(0x10),
  verifyResponse(0x11),
  fileTransfer(0x20),
  peerState(0x21);

  const NoisePayloadType(this.code);
  final int code;

  static NoisePayloadType? fromCode(int code) {
    for (final value in NoisePayloadType.values) {
      if (value.code == code) return value;
    }
    return null;
  }
}

/// Inner decrypted payload inside a `MessageType.NOISE_ENCRYPTED` frame.
class NoisePayload {
  NoisePayload({required this.type, required Uint8List data})
    : data = Uint8List.fromList(data);

  final NoisePayloadType type;
  final Uint8List data;

  Uint8List encode() {
    final out = Uint8List(1 + data.length);
    out[0] = type.code & 0xFF;
    out.setRange(1, out.length, data);
    return out;
  }

  static NoisePayload? decode(Uint8List raw) {
    if (raw.isEmpty) return null;
    final type = NoisePayloadType.fromCode(raw[0]);
    if (type == null) return null;
    return NoisePayload(
      type: type,
      data: Uint8List.sublistView(raw, 1),
    );
  }
}

/// Official `PrivateMessagePacket` TLV (`0x00 = messageID`, `0x01 = content`).
class PrivateMessagePacket {
  const PrivateMessagePacket({
    required this.messageId,
    required this.content,
  });

  final String messageId;
  final String content;

  /// Encodes to TLV `[type(1)][len(1)][utf8]`. Returns null if >255 bytes.
  Uint8List? encode() {
    final idBytes = utf8.encode(messageId);
    final contentBytes = utf8.encode(content);
    if (idBytes.length > 255 || contentBytes.length > 255) return null;
    final builder = BytesBuilder(copy: false)
      ..addByte(0x00)
      ..addByte(idBytes.length)
      ..add(idBytes)
      ..addByte(0x01)
      ..addByte(contentBytes.length)
      ..add(contentBytes);
    return builder.toBytes();
  }

  static PrivateMessagePacket? decode(Uint8List data) {
    var offset = 0;
    String? msgId;
    String? content;
    while (offset + 2 <= data.length) {
      final type = data[offset++];
      final len = data[offset++];
      if (offset + len > data.length) return null;
      final value = Uint8List.sublistView(data, offset, offset + len);
      offset += len;
      if (type == 0x00) {
        msgId = utf8.decode(value, allowMalformed: true);
      } else if (type == 0x01) {
        content = utf8.decode(value, allowMalformed: true);
      }
    }
    if (msgId == null || content == null) return null;
    return PrivateMessagePacket(messageId: msgId, content: content);
  }

  /// Splits long text cleanly into <=255-UTF8-byte chunks for wire compatibility.
  static List<String> chunkTextForWire(String text, {int maxBytes = 240}) {
    final encoded = utf8.encode(text);
    if (encoded.length <= 255) return <String>[text];
    final chunks = <String>[];
    final buf = StringBuffer();
    var currentBytes = 0;
    for (final rune in text.runes) {
      final char = String.fromCharCode(rune);
      final charLen = utf8.encode(char).length;
      if (currentBytes + charLen > maxBytes && buf.isNotEmpty) {
        chunks.add(buf.toString());
        buf.clear();
        currentBytes = 0;
      }
      buf.write(char);
      currentBytes += charLen;
    }
    if (buf.isNotEmpty) chunks.add(buf.toString());
    return chunks;
  }
}

/// Official `FragmentPayload` (`MessageType.FRAGMENT = 0x20`, 13-byte header).
class FragmentPayload {
  FragmentPayload({
    required Uint8List fragmentId,
    required this.index,
    required this.total,
    required this.originalType,
    required Uint8List data,
  }) : fragmentId = Uint8List.fromList(fragmentId),
       data = Uint8List.fromList(data) {
    if (this.fragmentId.length != 8) {
      throw const PacketFormatException('fragmentId must be 8 bytes');
    }
  }

  final Uint8List fragmentId;
  final int index;
  final int total;
  final int originalType;
  final Uint8List data;

  String get fragmentIdHex =>
      fragmentId.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  static Uint8List generateFragmentId([Random? rng]) {
    final r = rng ?? Random.secure();
    return Uint8List.fromList(List<int>.generate(8, (_) => r.nextInt(256)));
  }

  Uint8List encode() {
    final out = Uint8List(kFragmentHeaderSize + data.length);
    out.setRange(0, 8, fragmentId);
    final view = ByteData.sublistView(out);
    view.setUint16(8, index, Endian.big);
    view.setUint16(10, total, Endian.big);
    out[12] = originalType & 0xFF;
    out.setRange(kFragmentHeaderSize, out.length, data);
    return out;
  }

  static FragmentPayload? decode(Uint8List raw) {
    if (raw.length < kFragmentHeaderSize) return null;
    final view = ByteData.sublistView(raw);
    final fid = Uint8List.sublistView(raw, 0, 8);
    final index = view.getUint16(8, Endian.big);
    final total = view.getUint16(10, Endian.big);
    final origType = raw[12];
    if (total <= 0 || index >= total || total > kMaxFragmentsPerId) {
      return null;
    }
    return FragmentPayload(
      fragmentId: fid,
      index: index,
      total: total,
      originalType: origType,
      data: Uint8List.sublistView(raw, kFragmentHeaderSize),
    );
  }
}

/// Official `FragmentManager` splitting oversized frames (>512 bytes) and
/// reassembling incoming `MessageType.FRAGMENT` streams with bounded buffers.
class FragmentManager {
  final Map<String, _FragmentAssemblySlot> _slots =
      <String, _FragmentAssemblySlot>{};
  int _totalBufferedBytes = 0;

  static List<MeshPacket> createFragments(
    MeshPacket packet, {
    int maxFragments = kMaxFragmentsPerId,
    int fragmentSizeLimit = kFragmentSizeThreshold,
  }) {
    if (packet.type == PacketType.fragment) return <MeshPacket>[packet];
    final fullData = packet.encode(padding: false);
    if (fullData.length <= fragmentSizeLimit) {
      return <MeshPacket>[packet];
    }

    final hasRoute =
        packet.sourceRoute != null && packet.sourceRoute!.isNotEmpty;
    final headerSize = hasRoute ? kHeaderSizeV2 : kHeaderSizeV1;
    final recipientSize = packet.recipientId != null ? kRecipientIdBytes : 0;
    final routeSize =
        hasRoute ? (1 + packet.sourceRoute!.length * kSenderIdBytes) : 0;
    const paddingBuffer = 16;
    final overhead =
        headerSize +
        kSenderIdBytes +
        recipientSize +
        routeSize +
        kFragmentHeaderSize +
        paddingBuffer;
    final maxChunk = fragmentSizeLimit <= kFragmentSizeThreshold
        ? min(kMaxFragmentSize, fragmentSizeLimit - overhead)
        : max(1, fragmentSizeLimit - overhead);
    if (maxChunk <= 0) return const <MeshPacket>[];

    final requiredCount = (fullData.length + maxChunk - 1) ~/ maxChunk;
    if (requiredCount > maxFragments) return const <MeshPacket>[];

    final fragId = FragmentPayload.generateFragmentId();
    final out = <MeshPacket>[];
    for (var idx = 0; idx < requiredCount; idx++) {
      final start = idx * maxChunk;
      final end = min(start + maxChunk, fullData.length);
      final payload = FragmentPayload(
        fragmentId: fragId,
        index: idx,
        total: requiredCount,
        originalType: packet.type.code,
        data: Uint8List.sublistView(fullData, start, end),
      );
      out.add(
        MeshPacket(
          version: hasRoute ? kMeshProtocolVersionV2 : kMeshProtocolVersion,
          type: PacketType.fragment,
          ttl: packet.ttl,
          timestampMs: packet.timestampMs,
          senderId: packet.senderId,
          recipientId: packet.recipientId,
          sourceRoute: packet.sourceRoute,
          payload: payload.encode(),
          isPadded: false,
          signature: null,
        ),
      );
    }
    return out;
  }

  /// Accepts an incoming `PacketType.fragment` packet. Returns the reassembled
  /// inner [MeshPacket] once all chunks arrive and pass decode validation.
  MeshPacket? acceptFragment(MeshPacket packet, {DateTime? now}) {
    if (packet.type != PacketType.fragment) return null;
    final frag = FragmentPayload.decode(packet.payload);
    if (frag == null) return null;
    final currentTime = now ?? DateTime.now();
    pruneExpired(now: currentTime);

    final key = frag.fragmentIdHex;
    var slot = _slots[key];
    if (slot == null) {
      if (_slots.length >= 64) {
        final oldestKey = _slots.keys.first;
        final removed = _slots.remove(oldestKey);
        if (removed != null) _totalBufferedBytes -= removed.bufferedBytes;
      }
      slot = _FragmentAssemblySlot(
        total: frag.total,
        createdAt: currentTime,
      );
      _slots[key] = slot;
    } else if (slot.total != frag.total) {
      _totalBufferedBytes -= slot.bufferedBytes;
      slot = _FragmentAssemblySlot(
        total: frag.total,
        createdAt: currentTime,
      );
      _slots[key] = slot;
    }

    if (slot.parts[frag.index] != null) return null;
    if (_totalBufferedBytes + frag.data.length > kMaxFragmentTotalBytes) {
      return null;
    }
    slot.parts[frag.index] = frag.data;
    slot.bufferedBytes += frag.data.length;
    _totalBufferedBytes += frag.data.length;

    if (!slot.isComplete) return null;

    _slots.remove(key);
    _totalBufferedBytes -= slot.bufferedBytes;

    final builder = BytesBuilder(copy: false);
    for (final chunk in slot.parts) {
      builder.add(chunk!);
    }
    try {
      return MeshPacket.decode(builder.toBytes());
    } on PacketFormatException {
      return null;
    }
  }

  void pruneExpired({DateTime? now}) {
    final currentTime = now ?? DateTime.now();
    final expiredKeys = <String>[];
    for (final entry in _slots.entries) {
      if (currentTime.difference(entry.value.createdAt).inMilliseconds >
          kFragmentTimeoutMs) {
        expiredKeys.add(entry.key);
      }
    }
    for (final k in expiredKeys) {
      final removed = _slots.remove(k);
      if (removed != null) _totalBufferedBytes -= removed.bufferedBytes;
    }
  }

  void clear() {
    _slots.clear();
    _totalBufferedBytes = 0;
  }
}

class _FragmentAssemblySlot {
  _FragmentAssemblySlot({required this.total, required this.createdAt})
    : parts = List<Uint8List?>.filled(total, null);

  final int total;
  final DateTime createdAt;
  final List<Uint8List?> parts;
  int bufferedBytes = 0;

  bool get isComplete => parts.every((p) => p != null);
}

/// Encrypted media packet TLV (`0x01 name`, `0x02 size`, `0x03 mime`, `0x04 data`).
class MeshFilePacket {
  MeshFilePacket({
    required String fileName,
    required this.mimeType,
    required Uint8List content,
    int? fileSize,
  }) : fileName = sanitizeFileName(fileName),
       content = Uint8List.fromList(content),
       fileSize = fileSize ?? content.length;

  final String fileName;
  final int fileSize;
  final String mimeType;
  final Uint8List content;

  static String sanitizeFileName(String raw) {
    final base = raw.split(RegExp(r'[/\\]')).last.trim();
    final cleaned = base
        .replaceAll('..', '_')
        .replaceAll(RegExp(r'[^\w.\- ]'), '_')
        .trim();
    if (cleaned.isEmpty || cleaned == '.' || cleaned == '..') {
      return 'file_${DateTime.now().millisecondsSinceEpoch}.bin';
    }
    return cleaned.length > 96 ? cleaned.substring(cleaned.length - 96) : cleaned;
  }

  Uint8List? encode() {
    if (content.length > kMaxPayloadLength) return null;
    final nameBytes = utf8.encode(fileName);
    final mimeBytes = utf8.encode(mimeType);
    if (nameBytes.length > 0xFFFF || mimeBytes.length > 0xFFFF) return null;

    final builder = BytesBuilder(copy: true);
    final header2 = ByteData(2);
    final header4 = ByteData(4);

    // 0x01 fileName (2-byte BE length)
    builder.addByte(0x01);
    header2.setUint16(0, nameBytes.length, Endian.big);
    builder.add(header2.buffer.asUint8List());
    builder.add(nameBytes);

    // 0x02 fileSize (2-byte length = 4, 4-byte uint32 BE)
    builder.addByte(0x02);
    header2.setUint16(0, 4, Endian.big);
    builder.add(header2.buffer.asUint8List());
    header4.setUint32(0, fileSize, Endian.big);
    builder.add(header4.buffer.asUint8List());

    // 0x03 mimeType (2-byte BE length)
    builder.addByte(0x03);
    header2.setUint16(0, mimeBytes.length, Endian.big);
    builder.add(header2.buffer.asUint8List());
    builder.add(mimeBytes);

    // 0x04 content (4-byte uint32 BE length)
    builder.addByte(0x04);
    header4.setUint32(0, content.length, Endian.big);
    builder.add(header4.buffer.asUint8List());
    builder.add(content);

    return builder.toBytes();
  }

  static MeshFilePacket? decode(Uint8List data) {
    if (data.length < 10) return null;
    final view = ByteData.sublistView(data);
    var offset = 0;
    String? fileName;
    int? fileSize;
    String? mimeType;
    Uint8List? content;

    while (offset < data.length) {
      final tlvType = data[offset++];
      if (tlvType == 0x04) {
        if (offset + 4 > data.length) return null;
        final len = view.getUint32(offset, Endian.big);
        offset += 4;
        if (len > kMaxPayloadLength || offset + len > data.length) return null;
        content = Uint8List.fromList(
          Uint8List.sublistView(data, offset, offset + len),
        );
        offset += len;
      } else {
        if (offset + 2 > data.length) return null;
        final len = view.getUint16(offset, Endian.big);
        offset += 2;
        if (offset + len > data.length) return null;
        final val = Uint8List.sublistView(data, offset, offset + len);
        offset += len;
        if (tlvType == 0x01) {
          fileName = utf8.decode(val, allowMalformed: true);
        } else if (tlvType == 0x02 && val.length >= 4) {
          fileSize = ByteData.sublistView(val).getUint32(0, Endian.big);
        } else if (tlvType == 0x03) {
          mimeType = utf8.decode(val, allowMalformed: true);
        }
      }
    }

    if (fileName == null || mimeType == null || content == null) return null;
    return MeshFilePacket(
      fileName: fileName,
      fileSize: fileSize ?? content.length,
      mimeType: mimeType,
      content: content,
    );
  }
}

/// Official `FavoriteControlMessage` sent as a `PrivateMessagePacket`.
class FavoriteControlMessage {
  const FavoriteControlMessage({required this.isFavorite, this.npub});

  final bool isFavorite;
  final String? npub;

  String encode() {
    final tag = isFavorite ? '[FAVORITED]' : '[UNFAVORITED]';
    return '$tag:${npub ?? ''}';
  }

  static FavoriteControlMessage? parse(String content) {
    if (content.startsWith('[FAVORITED]:')) {
      final npub = content.substring('[FAVORITED]:'.length).trim();
      return FavoriteControlMessage(
        isFavorite: true,
        npub: npub.isEmpty ? null : npub,
      );
    }
    if (content.startsWith('[UNFAVORITED]:')) {
      final npub = content.substring('[UNFAVORITED]:'.length).trim();
      return FavoriteControlMessage(
        isFavorite: false,
        npub: npub.isEmpty ? null : npub,
      );
    }
    return null;
  }
}
