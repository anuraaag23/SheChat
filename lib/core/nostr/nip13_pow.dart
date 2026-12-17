import 'dart:async';

import 'nostr_client.dart';

/// NIP-13 Proof-of-Work utilities for Nostr event mining and anti-spam verification.
abstract final class Nip13Pow {
  static const int maxSupportedDifficulty = 24;

  /// Counts leading zero bits in a 64-character lowercase/uppercase hex Nostr event ID.
  /// Returns `0` for malformed inputs.
  static int countLeadingZeroBits(String eventIdHex) {
    final clean = eventIdHex.trim();
    if (clean.length != 64) return 0;

    var bits = 0;
    for (var i = 0; i < clean.length; i++) {
      final nibble = _hexNibble(clean.codeUnitAt(i));
      if (nibble < 0) return 0;
      if (nibble == 0) {
        bits += 4;
      } else {
        if (nibble < 2) {
          bits += 3;
        } else if (nibble < 4) {
          bits += 2;
        } else if (nibble < 8) {
          bits += 1;
        }
        break;
      }
    }
    return bits;
  }

  /// Extracts the committed target difficulty from an optional `["nonce", val, target]` tag.
  static int? committedDifficulty(NostrEvent event) {
    for (final tag in event.tags) {
      if (tag.isNotEmpty && tag[0] == 'nonce' && tag.length >= 3) {
        return int.tryParse(tag[2]);
      }
    }
    return null;
  }

  /// Verifies that [event] satisfies at least [minDifficulty] leading zero bits
  /// and that any committed `nonce` target does not claim a lower threshold.
  static bool meetsDifficulty(NostrEvent event, int minDifficulty) {
    if (minDifficulty <= 0) return true;
    final achieved = countLeadingZeroBits(event.id);
    if (achieved < minDifficulty) return false;
    final committed = committedDifficulty(event);
    if (committed != null && committed < minDifficulty) return false;
    return true;
  }

  /// Mines a BIP-340 signed Nostr event whose ID has at least [targetDifficulty]
  /// leading zero bits, yielding periodically to keep high-refresh UI fluid.
  static Future<NostrEvent> mineSignedEvent({
    required String privateKeyHex,
    required String publicKeyHex,
    required int kind,
    required List<List<String>> baseTags,
    required String content,
    required int targetDifficulty,
    int? createdAt,
    int maxIterations = 350000,
  }) async {
    final clampedTarget = targetDifficulty.clamp(0, maxSupportedDifficulty);
    if (clampedTarget <= 0) {
      return NostrEvent.createSigned(
        privateKeyHex: privateKeyHex,
        kind: kind,
        tags: baseTags,
        content: content,
        createdAt: createdAt,
      );
    }

    final cleanBase = baseTags
        .where((tag) => tag.isEmpty || tag[0] != 'nonce')
        .map((tag) => List<String>.from(tag))
        .toList();
    var ts = createdAt ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final targetStr = clampedTarget.toString();

    for (var nonce = 0; nonce < maxIterations; nonce++) {
      final candidateTags = <List<String>>[
        ...cleanBase,
        <String>['nonce', nonce.toString(), targetStr],
      ];
      final candidateId = NostrEvent.computeId(
        pubkey: publicKeyHex,
        createdAt: ts,
        kind: kind,
        tags: candidateTags,
        content: content,
      );
      if (countLeadingZeroBits(candidateId) >= clampedTarget) {
        return NostrEvent.createSigned(
          privateKeyHex: privateKeyHex,
          kind: kind,
          tags: candidateTags,
          content: content,
          createdAt: ts,
        );
      }
      if (nonce > 0 && nonce % 2048 == 0) {
        // Yield a frame slice so 120-240Hz animations remain responsive during PoW.
        await Future<void>.delayed(Duration.zero);
        if (createdAt == null) {
          ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        }
      }
    }

    // Fallback: publish without dropping user's message if difficulty budget exceeded.
    return NostrEvent.createSigned(
      privateKeyHex: privateKeyHex,
      kind: kind,
      tags: cleanBase,
      content: content,
      createdAt: ts,
    );
  }

  static int _hexNibble(int codeUnit) {
    if (codeUnit >= 0x30 && codeUnit <= 0x39) return codeUnit - 0x30;
    if (codeUnit >= 0x61 && codeUnit <= 0x66) return codeUnit - 0x61 + 10;
    if (codeUnit >= 0x41 && codeUnit <= 0x46) return codeUnit - 0x41 + 10;
    return -1;
  }
}
