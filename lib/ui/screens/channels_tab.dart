import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/shechat_controller.dart';
import '../liquid_glass/liquid_glass_slider.dart';
import '../liquid_glass/liquid_glass_surface.dart';
import 'geohash_picker_sheet.dart';
import 'verify_qr_sheet.dart';

class ChannelsTab extends StatefulWidget {
  const ChannelsTab({super.key, required this.controller});

  final SheChatController controller;

  @override
  State<ChannelsTab> createState() => _ChannelsTabState();
}

class _ChannelsTabState extends State<ChannelsTab> {
  final TextEditingController _searchController = TextEditingController();
  int _segmentIndex = 0; // 0: All, 1: Joined, 2: Locked
  String _query = '';

  static const List<Color> _palette = <Color>[
    Color(0xFF007AFF),
    Color(0xFFFF9500),
    Color(0xFF5856D6),
    Color(0xFF34C759),
    Color(0xFFFF2D55),
    Color(0xFF32ADE6),
    Color(0xFFAF52DE),
  ];

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _showCreateChannelDialog() async {
    final nameCtrl = TextEditingController();
    final passCtrl = TextEditingController();
    final result = await showDialog<({String name, String password})>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        title: const Text(
          'Join or Create Channel',
          style: TextStyle(fontWeight: FontWeight.w700, color: Colors.black),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: nameCtrl,
              autofocus: true,
              style: const TextStyle(color: Colors.black),
              decoration: const InputDecoration(
                hintText: '#ops or #geo-tdr1y',
                labelText: 'Channel name',
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: passCtrl,
              obscureText: true,
              style: const TextStyle(color: Colors.black),
              decoration: const InputDecoration(
                hintText: 'Leave blank for public channel',
                labelText: 'Optional password (E2EE)',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFF007AFF)),
            onPressed: () => Navigator.of(ctx).pop(
              (name: nameCtrl.text.trim(), password: passCtrl.text),
            ),
            child: const Text('Join'),
          ),
        ],
      ),
    );
    nameCtrl.dispose();
    passCtrl.dispose();
    if (result != null && result.name.isNotEmpty) {
      await widget.controller.joinChannel(
        result.name,
        password: result.password,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final allChannels = c.rooms.where((r) => !r.startsWith('dm:')).toList();
    final lockedSet = c.lockedChannels;

    final visible = allChannels.where((room) {
      if (_segmentIndex == 2 && !lockedSet.contains(room.toLowerCase())) {
        return false;
      }
      if (_query.isNotEmpty && !room.toLowerCase().contains(_query)) {
        return false;
      }
      return true;
    }).toList(growable: false);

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
                      'Channels',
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
                    semanticLabel: 'Worldwide Geohash',
                    onTap: () => unawaited(showGeohashPickerSheet(context, c)),
                    child: const Icon(
                      Icons.public_rounded,
                      size: 21,
                      color: Color(0xFF007AFF),
                    ),
                  ),
                  const SizedBox(width: 8),
                  LiquidGlassTapButton(
                    width: 44,
                    height: 44,
                    glassStrength: c.glassTransparency,
                    semanticLabel: 'New channel',
                    onTap: () => unawaited(_showCreateChannelDialog()),
                    child: const Icon(
                      Icons.add_rounded,
                      size: 24,
                      color: Color(0xFF007AFF),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Container(
          height: 38,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: const Color(0x1F767680),
            borderRadius: BorderRadius.circular(19),
          ),
          child: Row(
            children: [
              const Icon(Icons.search_rounded, size: 18, color: Color(0x993C3C43)),
              const SizedBox(width: 7),
              Expanded(
                child: TextField(
                  controller: _searchController,
                  autofocus: false,
                  onChanged: (v) => setState(() => _query = v.trim().toLowerCase()),
                  onSubmitted: (v) {
                    if (v.trim().isNotEmpty) {
                      _searchController.clear();
                      setState(() => _query = '');
                      unawaited(c.joinChannel(v));
                    }
                  },
                  style: const TextStyle(fontSize: 17, color: Colors.black),
                  decoration: const InputDecoration(
                    isDense: true,
                    border: InputBorder.none,
                    hintText: 'Search or join #channel',
                    hintStyle: TextStyle(fontSize: 17, color: Color(0x993C3C43)),
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        LiquidGlassSegmentedControl(
          segments: const <String>['All', 'Joined', 'Locked'],
          selectedIndex: _segmentIndex,
          onChanged: (idx) => setState(() => _segmentIndex = idx),
        ),
        const SizedBox(height: 16),
        Container(
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(24),
          ),
          child: visible.isEmpty
              ? Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
                  child: Text(
                    _segmentIndex == 2
                        ? 'No password-locked channels yet. Tap + to create a locked E2EE channel.'
                        : 'No matching channels. Press Enter or tap + to join.',
                    style: const TextStyle(fontSize: 15, color: Color(0xBF3C3C43)),
                  ),
                )
              : Column(
                  children: [
                    for (var i = 0; i < visible.length; i++) ...[
                      if (i > 0)
                        const Padding(
                          padding: EdgeInsets.only(left: 68),
                          child: Divider(
                            height: 0.5,
                            thickness: 0.5,
                            color: Color(0x4A3C3C43),
                          ),
                        ),
                      _ChannelRow(
                        roomId: visible[i],
                        color: _palette[i % _palette.length],
                        locked: lockedSet.contains(visible[i].toLowerCase()),
                        controller: c,
                      ),
                    ],
                  ],
                ),
        ),
      ],
    );
  }
}

class _ChannelRow extends StatelessWidget {
  const _ChannelRow({
    required this.roomId,
    required this.color,
    required this.locked,
    required this.controller,
  });

  final String roomId;
  final Color color;
  final bool locked;
  final SheChatController controller;

  @override
  Widget build(BuildContext context) {
    final msgs = controller.messagesFor(roomId);
    final last = msgs.isNotEmpty ? msgs.last : null;
    final unread = controller.unreadFor(roomId);
    final displayName = roomId.startsWith('#') ? roomId.substring(1) : roomId;

    String timeText = '';
    if (last != null) {
      final dt = DateTime.fromMillisecondsSinceEpoch(last.timestampMs);
      timeText =
          '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
    }

    return InkWell(
      onTap: () => controller.openChat(roomId),
      onLongPress: roomId == SheChatController.defaultRoomId
          ? null
          : () => unawaited(controller.submitInput('/leave $roomId')),
      borderRadius: BorderRadius.circular(20),
      child: SizedBox(
        height: 64,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: locked ? const Color(0xFF5856D6) : color,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Center(
                  child: locked
                      ? const Icon(Icons.lock_outline, color: Colors.white, size: 20)
                      : const Text(
                          '#',
                          style: TextStyle(
                            fontSize: 21,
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
                            displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w600,
                              color: Colors.black,
                            ),
                          ),
                        ),
                        if (timeText.isNotEmpty)
                          Text(
                            timeText,
                            style: const TextStyle(
                              fontSize: 15,
                              color: Color(0xBF3C3C43),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 1),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            last != null
                                ? (last.isSystem
                                    ? last.text
                                    : '${last.senderNickname}: ${last.text}')
                                : (locked ? 'Password protected' : 'No new messages'),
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
                              horizontal: 6,
                              vertical: 1,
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
