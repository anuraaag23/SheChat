import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../app/shechat_controller.dart';
import '../../core/mesh/mesh_router.dart';
import '../../core/mesh/mesh_transport.dart';
import '../liquid_glass/liquid_glass_surface.dart';
import 'verify_qr_sheet.dart';

class NearbyTab extends StatefulWidget {
  const NearbyTab({super.key, required this.controller});

  final SheChatController controller;

  @override
  State<NearbyTab> createState() => _NearbyTabState();
}

class _NearbyTabState extends State<NearbyTab>
    with SingleTickerProviderStateMixin {
  late final AnimationController _radarPulse;
  final TextEditingController _searchController = TextEditingController();
  bool _searching = false;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _radarPulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2600),
    )..repeat();
  }

  @override
  void dispose() {
    _radarPulse.dispose();
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final filteredPeers = _query.isEmpty
        ? c.peers
        : c.peers
            .where(
              (p) =>
                  p.nickname.toLowerCase().contains(_query) ||
                  p.shortId.toLowerCase().contains(_query),
            )
            .toList(growable: false);

    final needsPerm =
        !c.hasBlePermissions || c.bleState == BleAdapterState.unauthorized;
    final btOff = c.bleState == BleAdapterState.poweredOff;
    final radioInactive = btOff || needsPerm;
    if (radioInactive && _radarPulse.isAnimating) {
      _radarPulse.stop();
    } else if (!radioInactive && !_radarPulse.isAnimating) {
      _radarPulse.repeat();
    }
    final visiblePeers = radioInactive
        ? const <MeshPeer>[]
        : filteredPeers.where((p) => !p.isBlocked).toList(growable: false);
    final directPeers = visiblePeers.where((p) => p.isDirectBle).toList(growable: false);
    final displayCount = directPeers.isNotEmpty ? directPeers.length : visiblePeers.length;

    return PopScope(
      canPop: !_searching,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _searching) {
          setState(() {
            _searching = false;
            _query = '';
            _searchController.clear();
          });
        }
      },
      child: ListView(
        physics: const BouncingScrollPhysics(
          decelerationRate: ScrollDecelerationRate.fast,
          parent: AlwaysScrollableScrollPhysics(),
        ),
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 118),
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: TripleTapPanicTrigger(
                    onPanicWipe: c.panicWipe,
                    child: const Padding(
                      padding: EdgeInsets.symmetric(vertical: 6),
                      child: Text(
                        'Nearby',
                        style: TextStyle(
                          fontSize: 34,
                          fontWeight: FontWeight.w700,
                          color: Colors.black,
                          letterSpacing: 0.1,
                        ),
                      ),
                    ),
                  ),
                ),
                Row(
                  children: [
                    LiquidGlassTapButton(
                      width: 44,
                      height: 44,
                      glassStrength: c.glassTransparency,
                      semanticLabel: 'Verify QR',
                      onTap: () => unawaited(showVerifyQrSheet(context, c)),
                      child: const Icon(
                        Icons.qr_code_scanner_rounded,
                        size: 20,
                        color: Color(0xFF007AFF),
                      ),
                    ),
                    const SizedBox(width: 8),
                    LiquidGlassTapButton(
                      width: 44,
                      height: 44,
                      glassStrength: c.glassTransparency,
                      semanticLabel: 'Search peers',
                      onTap: () => setState(() {
                        _searching = !_searching;
                        if (!_searching) {
                          _query = '';
                          _searchController.clear();
                        }
                      }),
                      child: Icon(
                        _searching ? Icons.close_rounded : Icons.search_rounded,
                        size: 21,
                        color: const Color(0xFF007AFF),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (_searching) ...[
            const SizedBox(height: 10),
            Container(
              height: 40,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              decoration: BoxDecoration(
                color: const Color(0x1F767680),
                borderRadius: BorderRadius.circular(20),
              ),
              child: Row(
                children: [
                  const Icon(Icons.search_rounded, size: 18, color: Color(0x993C3C43)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      controller: _searchController,
                      // Intentional autofocus=false so keyboard opens only on explicit tap.
                      autofocus: false,
                      onChanged: (v) => setState(() => _query = v.trim().toLowerCase()),
                      style: const TextStyle(fontSize: 16, color: Colors.black),
                      decoration: const InputDecoration(
                        isDense: true,
                        border: InputBorder.none,
                        hintText: 'Filter nearby peers',
                        hintStyle: TextStyle(color: Color(0x993C3C43)),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          if (needsPerm || btOff) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(22),
              ),
              child: Row(
                children: [
                  const Icon(Icons.bluetooth_disabled_rounded, color: Color(0xFFFF9500)),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      needsPerm
                          ? 'Grant Bluetooth permissions to discover nearby mesh peers.'
                          : 'Bluetooth is off. Enable Bluetooth for local mesh.',
                      style: const TextStyle(fontSize: 14, color: Colors.black87),
                    ),
                  ),
                  if (needsPerm)
                    TextButton(
                      onPressed: () => unawaited(c.requestPermissionsAndRestartMesh()),
                      child: const Text(
                        'Allow',
                        style: TextStyle(
                          color: Color(0xFF007AFF),
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 14),
          // Animated Radar Card
          RepaintBoundary(
            child: Container(
              height: 176,
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(24),
              ),
              child: Stack(
                children: [
                  Positioned.fill(
                    child: AnimatedBuilder(
                      animation: _radarPulse,
                      builder: (_, _) => CustomPaint(
                        painter: _RadarPainter(
                          progress: _radarPulse.value,
                          peers: visiblePeers,
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    left: 16,
                    bottom: 12,
                    child: Text(
                      btOff
                          ? 'Bluetooth is off'
                          : (needsPerm
                              ? 'Bluetooth permission required'
                              : (visiblePeers.isEmpty
                                  ? 'Scanning Bluetooth mesh...'
                                  : '$displayCount ${displayCount == 1 ? 'person' : 'people'} in range')),
                      style: const TextStyle(
                        fontSize: 13,
                        color: Color(0xBF3C3C43),
                        letterSpacing: -0.1,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 22, 16, 7),
            child: Text(
              'PEOPLE AROUND YOU',
              style: TextStyle(
                fontSize: 13,
                color: Color(0xBF3C3C43),
                letterSpacing: -0.1,
              ),
            ),
          ),
          Container(
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(24),
            ),
            child: visiblePeers.isEmpty
                ? Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
                    child: Text(
                      btOff
                          ? 'Turn Bluetooth on to discover nearby people.'
                          : (needsPerm
                              ? 'Allow Bluetooth access to discover nearby people.'
                              : 'No nearby devices detected yet.'),
                      style: const TextStyle(
                        fontSize: 15,
                        color: Color(0xBF3C3C43),
                        height: 1.35,
                      ),
                    ),
                  )
                : Column(
                    children: [
                      for (var i = 0; i < visiblePeers.length; i++) ...[
                        if (i > 0)
                          const Padding(
                            padding: EdgeInsets.only(left: 70),
                            child: Divider(
                              height: 0.5,
                              thickness: 0.5,
                              color: Color(0x4A3C3C43),
                            ),
                          ),
                        _PeerListRow(
                          peer: visiblePeers[i],
                          onTap: () => c.openChat('dm:${visiblePeers[i].peerIdHex}'),
                          onLongPress: () => unawaited(_showPeerOptionsSheet(context, c, visiblePeers[i])),
                        ),
                      ],
                    ],
                  ),
          ),
        ],
      ),
    );
  }
  static Future<void> _showPeerOptionsSheet(
    BuildContext context,
    SheChatController c,
    MeshPeer peer,
  ) async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFFF2F2F7),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => Padding(
        padding: EdgeInsets.fromLTRB(
          16,
          16,
          16,
          MediaQuery.paddingOf(ctx).bottom + 24,
        ),
        child: Container(
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(24),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.chat_bubble_outline_rounded, color: Color(0xFF007AFF)),
                title: Text('Message ${peer.nickname}'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  c.openChat('dm:${peer.peerIdHex}');
                },
              ),
              const Divider(height: 0.5, indent: 56),
              ListTile(
                leading: Icon(
                  peer.isFavorite ? Icons.star_rounded : Icons.star_border_rounded,
                  color: const Color(0xFFFF9500),
                ),
                title: Text(peer.isFavorite ? 'Remove from Favorites' : 'Add to Favorites'),
                subtitle: peer.theyFavoritedUs
                    ? const Text('Favorited you back · Nostr offline DM enabled')
                    : null,
                onTap: () {
                  Navigator.of(ctx).pop();
                  unawaited(c.togglePeerFavorite(peer.peerIdHex));
                },
              ),
              const Divider(height: 0.5, indent: 56),
              ListTile(
                leading: const Icon(Icons.qr_code_scanner_rounded, color: Color(0xFF5856D6)),
                title: const Text('Verify keys via QR'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  unawaited(showVerifyQrSheet(context, c));
                },
              ),
              const Divider(height: 0.5, indent: 56),
              ListTile(
                leading: Icon(
                  peer.isBlocked ? Icons.check_circle_outline : Icons.block_rounded,
                  color: const Color(0xFFFF3B30),
                ),
                title: Text(peer.isBlocked ? 'Unblock peer' : 'Block peer'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  c.setPeerBlocked(peer.peerIdHex, !peer.isBlocked);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PeerListRow extends StatelessWidget {
  const _PeerListRow({
    required this.peer,
    required this.onTap,
    required this.onLongPress,
  });

  final MeshPeer peer;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    final initial = peer.nickname.isNotEmpty
        ? peer.nickname.substring(0, 1).toUpperCase()
        : '?';
    final statusText = peer.isDirectBle
        ? (peer.rssi != null ? 'Direct · ${peer.rssi} dBm' : 'Direct · BLE')
        : 'Relayed · Mesh';

    return InkWell(
      onTap: onTap,
      onLongPress: onLongPress,
      borderRadius: BorderRadius.circular(20),
      child: SizedBox(
        height: 62,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: const BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: <Color>[Color(0xFFA3A9B8), Color(0xFF80869A)],
                  ),
                ),
                child: Center(
                  child: Text(
                    initial,
                    style: const TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w600,
                      color: Colors.white,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            peer.nickname,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w600,
                              color: Colors.black,
                              letterSpacing: -0.37,
                            ),
                          ),
                        ),
                        if (peer.isVerified) ...[
                          const SizedBox(width: 4),
                          const Icon(
                            Icons.verified_rounded,
                            size: 16,
                            color: Color(0xFF007AFF),
                          ),
                        ],
                        if (peer.isFavorite) ...[
                          const SizedBox(width: 3),
                          const Icon(
                            Icons.star_rounded,
                            size: 16,
                            color: Color(0xFFFF9500),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 1),
                    Text(
                      statusText,
                      style: const TextStyle(
                        fontSize: 15,
                        color: Color(0xBF3C3C43),
                        letterSpacing: -0.24,
                      ),
                    ),
                  ],
                ),
              ),
              const Icon(
                Icons.chevron_right_rounded,
                size: 20,
                color: Color(0x593C3C43),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RadarPainter extends CustomPainter {
  const _RadarPainter({required this.progress, required this.peers});

  final double progress;
  final List<MeshPeer> peers;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);

    // Static concentric blue mesh rings (60, 122, 184 diameters)
    final innerFill = Paint()..color = const Color(0x1F007AFF);
    final ring1 = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0
      ..color = const Color(0x66007AFF);
    final ring2 = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0
      ..color = const Color(0x38007AFF);
    final ring3 = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0
      ..color = const Color(0x1F007AFF);

    canvas
      ..drawCircle(center, 30, innerFill)
      ..drawCircle(center, 30, ring1)
      ..drawCircle(center, 61, ring2)
      ..drawCircle(center, 92, ring3);

    // Smooth 144Hz-capable expanding radar sweep wave
    final waveRadius = 12 + progress * 82;
    final wavePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4
      ..color = const Color(0xFF007AFF).withValues(alpha: (1.0 - progress) * 0.35);
    canvas.drawCircle(center, waveRadius, wavePaint);

    // Peer dots positioned deterministically by peerId hash
    for (var i = 0; i < peers.length && i < 12; i++) {
      final p = peers[i];
      final angle = (p.peerIdHex.hashCode % 360) * math.pi / 180.0;
      final dist = p.isDirectBle ? 42.0 + (i % 3) * 10.0 : 70.0 + (i % 2) * 14.0;
      final pos = Offset(
        center.dx + math.cos(angle) * dist,
        center.dy + math.sin(angle) * dist * 0.68,
      );
      final dotColor = p.isDirectBle ? const Color(0xFF34C759) : const Color(0xFFFF9500);
      canvas.drawCircle(pos, 5.5, Paint()..color = dotColor);
    }

    // Center self dot with soft blue halo
    canvas
      ..drawCircle(center, 13, Paint()..color = const Color(0x33007AFF))
      ..drawCircle(center, 8, Paint()..color = const Color(0xFF007AFF));
  }

  @override
  bool shouldRepaint(_RadarPainter oldDelegate) =>
      oldDelegate.progress != progress || oldDelegate.peers.length != peers.length;
}
