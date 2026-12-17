import 'dart:typed_data';

/// Reference Dart implementation of the 4-byte BLE GATT chunking protocol
/// shared identically with Android (`BleMeshManager.kt`) and iOS (`BleMeshManager.swift`).
///
/// Header layout (4 bytes):
/// - byte 0: magic `0xBC`
/// - byte 1: `frameId` (`0..255` wrapping sequence)
/// - byte 2: `chunkIndex` (`0..totalChunks-1`)
/// - byte 3: `totalChunks` (`1..255`)
abstract final class BleChunker {
  static const int magic = 0xBC;
  static const int headerBytes = 4;
  static const int maxFrameBytes = 4096;

  static List<Uint8List> chunk(
    Uint8List frame, {
    required int frameId,
    required int maxChunkPayloadBytes,
  }) {
    if (frame.isEmpty || frame.length > maxFrameBytes) {
      throw ArgumentError('Frame size ${frame.length} out of bounds (1..$maxFrameBytes)');
    }
    if (maxChunkPayloadBytes < 1) {
      throw ArgumentError('maxChunkPayloadBytes must be >= 1');
    }
    final totalChunks = (frame.length + maxChunkPayloadBytes - 1) ~/ maxChunkPayloadBytes;
    if (totalChunks > 255) {
      throw ArgumentError('Chunk count $totalChunks exceeds 255 for payload size $maxChunkPayloadBytes');
    }
    final out = <Uint8List>[];
    for (var i = 0; i < totalChunks; i++) {
      final start = i * maxChunkPayloadBytes;
      final end = (start + maxChunkPayloadBytes > frame.length)
          ? frame.length
          : start + maxChunkPayloadBytes;
      final chunkLen = end - start;
      final packet = Uint8List(headerBytes + chunkLen)
        ..[0] = magic
        ..[1] = frameId & 0xFF
        ..[2] = i
        ..[3] = totalChunks
        ..setRange(headerBytes, headerBytes + chunkLen, frame, start);
      out.add(packet);
    }
    return out;
  }
}

class BleChunkReassembler {
  final Map<int, _AssemblySlot> _slots = <int, _AssemblySlot>{};

  /// Feeds one raw GATT write/notification chunk. Returns the complete reassembled
  /// frame when all chunks arrive, or `null` if still incomplete or invalid.
  Uint8List? accept(Uint8List chunk) {
    if (chunk.length <= BleChunker.headerBytes) return null;
    if (chunk[0] != BleChunker.magic) return null;
    final frameId = chunk[1];
    final idx = chunk[2];
    final total = chunk[3];
    if (total == 0 || idx >= total) return null;

    if (_slots.length > 32 && !_slots.containsKey(frameId)) {
      _slots.remove(_slots.keys.first);
    }

    final slot = _slots.putIfAbsent(frameId, () => _AssemblySlot(total));
    if (slot.total != total) {
      _slots[frameId] = _AssemblySlot(total);
    }
    final active = _slots[frameId]!;
    active.parts[idx] = Uint8List.fromList(
      Uint8List.sublistView(chunk, BleChunker.headerBytes),
    );
    if (!active.isComplete) return null;

    _slots.remove(frameId);
    final builder = BytesBuilder(copy: false);
    var totalLen = 0;
    for (final part in active.parts) {
      totalLen += part!.length;
      if (totalLen > BleChunker.maxFrameBytes) return null;
      builder.add(part);
    }
    return builder.toBytes();
  }

  void clear() => _slots.clear();
}

class _AssemblySlot {
  _AssemblySlot(this.total) : parts = List<Uint8List?>.filled(total, null);

  final int total;
  final List<Uint8List?> parts;

  bool get isComplete => parts.every((p) => p != null);
}
