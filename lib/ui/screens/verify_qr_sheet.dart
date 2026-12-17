import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../app/shechat_controller.dart';

/// SheChat triple-tap header panic wipe trigger (3 taps within 1.6s).
class TripleTapPanicTrigger extends StatefulWidget {
  const TripleTapPanicTrigger({
    super.key,
    required this.onPanicWipe,
    required this.child,
  });

  final Future<void> Function() onPanicWipe;
  final Widget child;

  @override
  State<TripleTapPanicTrigger> createState() => _TripleTapPanicTriggerState();
}

class _TripleTapPanicTriggerState extends State<TripleTapPanicTrigger> {
  final List<DateTime> _taps = <DateTime>[];

  void _onPointerDown(PointerDownEvent event) {
    final now = DateTime.now();
    _taps.removeWhere((t) => now.difference(t).inMilliseconds > 1600);
    _taps.add(now);
    if (_taps.length == 2) {
      HapticFeedback.selectionClick();
    } else if (_taps.length >= 3) {
      _taps.clear();
      HapticFeedback.heavyImpact();
      unawaited(widget.onPanicWipe());
    }
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: _onPointerDown,
      child: widget.child,
    );
  }
}

/// QR Identity card + live ZXing camera scanner sheet (`bitchat://verify` & `shechat://verify`).
Future<void> showVerifyQrSheet(
  BuildContext context,
  SheChatController c,
) async {
  final qrUri = await c.buildMyVerifyQrUri();
  if (!context.mounted || qrUri == null) return;

  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: const Color(0xFFF2F2F7),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (ctx) => Padding(
      padding: EdgeInsets.fromLTRB(
        20,
        16,
        20,
        MediaQuery.paddingOf(ctx).bottom + 24,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 38,
            height: 4,
            decoration: BoxDecoration(
              color: const Color(0x333C3C43),
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(height: 14),
          const Text(
            'Verify Identity QR',
            style: TextStyle(
              fontSize: 20,
              fontWeight: FontWeight.w700,
              color: Colors.black,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            'Signed by ${c.nickname} (${c.identity?.shortFingerprint ?? ''})',
            style: const TextStyle(fontSize: 13.5, color: Color(0xBF3C3C43)),
          ),
          const SizedBox(height: 16),
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(24),
              boxShadow: const <BoxShadow>[
                BoxShadow(
                  color: Color(0x14000000),
                  blurRadius: 16,
                  offset: Offset(0, 4),
                ),
              ],
            ),
            child: QrImageView(
              data: qrUri,
              version: QrVersions.auto,
              size: 210,
              backgroundColor: Colors.white,
            ),
          ),
          const SizedBox(height: 14),
          const Text(
            'Expires in 5 minutes · Ed25519 cryptographic proof',
            style: TextStyle(fontSize: 12, color: Color(0x993C3C43)),
          ),
          const SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            height: 48,
            child: FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: const Color(0xFF007AFF),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(24),
                ),
              ),
              onPressed: () async {
                Navigator.of(ctx).pop();
                final ok = await c.scanAndVerifyPeerQr();
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        ok
                            ? 'Peer cryptographic QR verified!'
                            : 'QR verification canceled or invalid.',
                      ),
                    ),
                  );
                }
              },
              icon: const Icon(Icons.qr_code_scanner_rounded),
              label: const Text(
                'Scan Peer QR',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(20),
                    ),
                  ),
                  onPressed: () {
                    Clipboard.setData(ClipboardData(text: qrUri));
                    Navigator.of(ctx).pop();
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('Verification URI copied')),
                    );
                  },
                  child: const Text('Copy URI'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(20),
                    ),
                  ),
                  onPressed: () async {
                    final clip = await Clipboard.getData(Clipboard.kTextPlain);
                    final text = clip?.text?.trim() ?? '';
                    if (!ctx.mounted) return;
                    if (!text.startsWith('bitchat://verify') &&
                        !text.startsWith('shechat://verify')) {
                      ScaffoldMessenger.of(ctx).showSnackBar(
                        const SnackBar(
                          content: Text('Clipboard has no verification URI'),
                        ),
                      );
                      return;
                    }
                    final res = await c.verifyScannedQrUri(text);
                    if (ctx.mounted) {
                      Navigator.of(ctx).pop();
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text(res.message)),
                      );
                    }
                  },
                  child: const Text('Paste Verify URI'),
                ),
              ),
            ],
          ),
        ],
      ),
    ),
  );
}
