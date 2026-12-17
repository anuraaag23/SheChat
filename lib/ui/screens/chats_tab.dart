import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/shechat_controller.dart';
import '../liquid_glass/liquid_glass_surface.dart';
import 'verify_qr_sheet.dart';

class ChatsTab extends StatelessWidget {
  const ChatsTab({super.key, required this.controller});

  final SheChatController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final dmRooms = c.rooms.where((r) => r.startsWith('dm:')).toList();
    final activeThreads = <String>[
      ...dmRooms,
      if (!dmRooms.contains(SheChatController.defaultRoomId))
        SheChatController.defaultRoomId,
    ];

    return ListView(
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
                      'Chats',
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
              LiquidGlassTapButton(
                width: 44,
                height: 44,
                glassStrength: c.glassTransparency,
                semanticLabel: 'New chat',
                onTap: () {
                  if (c.peers.isEmpty) {
                    c.openChat(SheChatController.defaultRoomId);
                  } else {
                    unawaited(_showComposeSheet(context, c));
                  }
                },
                child: const Icon(
                  Icons.edit_square,
                  size: 20,
                  color: Color(0xFF007AFF),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        Container(
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(24),
          ),
          child: Column(
            children: [
              for (var i = 0; i < activeThreads.length; i++) ...[
                if (i > 0)
                  const Padding(
                    padding: EdgeInsets.only(left: 70),
                    child: Divider(
                      height: 0.5,
                      thickness: 0.5,
                      color: Color(0x4A3C3C43),
                    ),
                  ),
                _ChatThreadRow(
                  roomId: activeThreads[i],
                  controller: c,
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
  static Future<void> _showComposeSheet(
    BuildContext context,
    SheChatController c,
  ) async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFFF2F2F7),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
        child: Container(
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(24),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < c.peers.length; i++) ...[
                if (i > 0) const Divider(height: 0.5, indent: 56),
                ListTile(
                  leading: const CircleAvatar(
                    backgroundColor: Color(0xFFFF9500),
                    foregroundColor: Colors.white,
                    child: Icon(Icons.person_rounded, size: 20),
                  ),
                  title: Text(c.peers[i].nickname),
                  subtitle: Text(
                    c.peers[i].isDirectBle ? 'Direct · BLE' : 'Relayed · Mesh',
                  ),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    c.openChat('dm:${c.peers[i].peerIdHex}');
                  },
                ),
              ],
              const Divider(height: 0.5, indent: 56),
              ListTile(
                leading: const CircleAvatar(
                  backgroundColor: Color(0xFF007AFF),
                  foregroundColor: Colors.white,
                  child: Icon(Icons.tag_rounded, size: 20),
                ),
                title: const Text('#mesh'),
                subtitle: const Text('Public broadcast channel'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  c.openChat(SheChatController.defaultRoomId);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ChatThreadRow extends StatelessWidget {
  const _ChatThreadRow({required this.roomId, required this.controller});

  final String roomId;
  final SheChatController controller;

  @override
  Widget build(BuildContext context) {
    final msgs = controller.messagesFor(roomId);
    final last = msgs.isNotEmpty ? msgs.last : null;
    final unread = controller.unreadFor(roomId);
    final title = controller.roomTitle(roomId).replaceFirst('@', '');
    final isDm = roomId.startsWith('dm:');
    final initial = title.isNotEmpty ? title[0].toUpperCase() : '#';

    String timeLabel = '';
    if (last != null) {
      final dt = DateTime.fromMillisecondsSinceEpoch(last.timestampMs);
      final hh = dt.hour.toString().padLeft(2, '0');
      final mm = dt.minute.toString().padLeft(2, '0');
      timeLabel = '$hh:$mm';
    }

    return InkWell(
      onTap: () => controller.openChat(roomId),
      borderRadius: BorderRadius.circular(20),
      child: SizedBox(
        height: 66,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: isDm
                        ? const <Color>[Color(0xFFFFB340), Color(0xFFFF9F0A)]
                        : const <Color>[Color(0xFF46A0FF), Color(0xFF007AFF)],
                  ),
                ),
                child: Center(
                  child: Text(
                    initial,
                    style: const TextStyle(
                      fontSize: 18,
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
                        Expanded(
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w600,
                              color: Colors.black,
                            ),
                          ),
                        ),
                        if (timeLabel.isNotEmpty)
                          Text(
                            timeLabel,
                            style: const TextStyle(
                              fontSize: 14,
                              color: Color(0xBF3C3C43),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            last?.text ?? 'No messages yet',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 15,
                              color: Color(0xBF3C3C43),
                            ),
                          ),
                        ),
                        if (unread > 0)
                          Container(
                            margin: const EdgeInsets.only(left: 8),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFF007AFF),
                              borderRadius: BorderRadius.circular(11),
                            ),
                            child: Text(
                              '$unread',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
