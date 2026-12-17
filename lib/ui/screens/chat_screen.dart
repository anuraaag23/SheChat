import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter/services.dart';

import '../../app/shechat_controller.dart';
import '../../core/cashu/cashu_wallet.dart';
import '../../core/mesh/mesh_router.dart';
import '../../core/mesh/mesh_transport.dart';
import '../liquid_glass/liquid_glass_surface.dart';
import 'geohash_picker_sheet.dart';
import 'how_it_works_sheet.dart';
import 'media_viewer_screen.dart';
import 'verify_qr_sheet.dart';

class ChatScreen extends StatefulWidget {
  const ChatScreen({
    super.key,
    required this.controller,
    required this.roomId,
    this.embeddedDesktop = false,
  });

  final SheChatController controller;
  final String roomId;
  final bool embeddedDesktop;

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final TextEditingController _inputController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  int _lastCount = 0;

  @override
  void initState() {
    super.initState();
    _lastCount = widget.controller.messagesFor(widget.roomId).length;
    widget.controller.addListener(_onUpdate);
  }

  @override
  void didUpdateWidget(ChatScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.roomId != widget.roomId) {
      _lastCount = widget.controller.messagesFor(widget.roomId).length;
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onUpdate);
    _inputController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  void _onUpdate() {
    if (!mounted) return;
    setState(() {});
    final count = widget.controller.messagesFor(widget.roomId).length;
    if (count > _lastCount) {
      _lastCount = count;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_scrollController.hasClients) return;
        final pos = _scrollController.position;
        if (pos.maxScrollExtent - pos.pixels < 180) {
          _scrollController.animateTo(
            pos.maxScrollExtent,
            duration: const Duration(milliseconds: 160),
            curve: Curves.easeOutCubic,
          );
        }
      });
    }
  }

  Future<void> _send() async {
    final text = _inputController.text.trim();
    if (text.isEmpty) return;
    _inputController.clear();
    await widget.controller.submitInput(text);
  }

  Future<void> _showInfoSheet() async {
    final c = widget.controller;
    final summary = c.debugIdentitySummary();
    final isDm = widget.roomId.startsWith('dm:') && !widget.roomId.startsWith('dm:nostr:');
    final peerId = isDm ? widget.roomId.substring(3) : null;
    final dmPeer = peerId != null
        ? c.peers.where((p) => p.peerIdHex == peerId).firstOrNull
        : null;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFFF2F2F7),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              c.roomTitle(widget.roomId),
              style: const TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.w700,
                color: Colors.black,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'Noise XX + ChaCha20-Poly1305 · BLE ${c.bleState.name} · '
              'Nostr ${c.nostrRelayCount} online',
              style: const TextStyle(fontSize: 13, color: Color(0xBF3C3C43)),
            ),
            if (dmPeer != null) ...[
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  ActionChip(
                    avatar: Icon(
                      dmPeer.isVerified ? Icons.verified_rounded : Icons.qr_code_scanner_rounded,
                      size: 18,
                      color: const Color(0xFF007AFF),
                    ),
                    label: Text(dmPeer.isVerified ? 'Verified' : 'Verify QR'),
                    onPressed: () {
                      Navigator.of(ctx).pop();
                      unawaited(showVerifyQrSheet(context, c));
                    },
                  ),
                  ActionChip(
                    avatar: Icon(
                      dmPeer.isFavorite ? Icons.star_rounded : Icons.star_border_rounded,
                      size: 18,
                      color: const Color(0xFFFF9500),
                    ),
                    label: Text(dmPeer.isFavorite ? 'Favorited' : 'Favorite'),
                    onPressed: () {
                      Navigator.of(ctx).pop();
                      unawaited(c.togglePeerFavorite(dmPeer.peerIdHex));
                    },
                  ),
                  ActionChip(
                    avatar: Icon(
                      dmPeer.isBlocked ? Icons.check_circle_outline : Icons.block_rounded,
                      size: 18,
                      color: const Color(0xFFFF3B30),
                    ),
                    label: Text(dmPeer.isBlocked ? 'Unblock' : 'Block'),
                    onPressed: () {
                      Navigator.of(ctx).pop();
                      c.setPeerBlocked(dmPeer.peerIdHex, !dmPeer.isBlocked);
                    },
                  ),
                ],
              ),
            ],
            const SizedBox(height: 14),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(18),
              ),
              child: SelectableText(
                summary,
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 11.5,
                  color: Colors.black87,
                ),
              ),
            ),
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () {
                    Clipboard.setData(ClipboardData(text: summary));
                    Navigator.of(ctx).pop();
                  },
                  child: const Text('Copy Identity JSON'),
                ),
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: const Text('Close'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _showSendCashuDialog() async {
    final c = widget.controller;
    final amtCtrl = TextEditingController();
    final memoCtrl = TextEditingController();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        title: const Text(
          'Send Cashu eCash',
          style: TextStyle(fontWeight: FontWeight.w700, color: Colors.black),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Available balance: ${c.cashuBalanceSats} sats',
              style: const TextStyle(fontSize: 13, color: Color(0xBF3C3C43)),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: amtCtrl,
              keyboardType: TextInputType.number,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: 'Amount (sats)',
                hintText: 'e.g. 21',
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: memoCtrl,
              decoration: const InputDecoration(
                labelText: 'Memo (optional)',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFF007AFF)),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Send eCash'),
          ),
        ],
      ),
    );
    final rawAmt = amtCtrl.text.trim();
    final rawMemo = memoCtrl.text.trim();
    amtCtrl.dispose();
    memoCtrl.dispose();
    if (confirmed != true) return;
    final sats = int.tryParse(rawAmt);
    if (sats != null && sats > 0) {
      await c.sendCashuPayment(
        amountSats: sats,
        roomId: widget.roomId,
        memo: rawMemo.isEmpty ? null : rawMemo,
      );
    }
  }

  Future<void> _showQuickActionsSheet() async {
    final c = widget.controller;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFFF2F2F7),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 20),
          child: Container(
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(24),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.photo_library_outlined, color: Color(0xFF007AFF)),
                title: const Text('Send compressed photo'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  unawaited(c.pickAndSendImage(widget.roomId));
                },
              ),
              const Divider(height: 0.5, indent: 56),
              ListTile(
                leading: const Icon(Icons.attach_file_rounded, color: Color(0xFFFF9500)),
                title: const Text('Send file (up to 10 MB)'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  unawaited(c.pickAndSendFile(widget.roomId));
                },
              ),
              const Divider(height: 0.5, indent: 56),
              ListTile(
                leading: const Icon(Icons.bolt_rounded, color: Color(0xFF34C759)),
                title: Text('Send Cashu eCash (${c.cashuBalanceSats} sats)'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  unawaited(_showSendCashuDialog());
                },
              ),
              const Divider(height: 0.5, indent: 56),
              ListTile(
                leading: const Icon(Icons.radar_rounded, color: Color(0xFF007AFF)),
                title: const Text('Discover nearby peers (/who)'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  unawaited(c.submitInput('/who'));
                },
              ),
              const Divider(height: 0.5, indent: 56),
              ListTile(
                leading: const Icon(Icons.public_rounded, color: Color(0xFF5856D6)),
                title: const Text('Worldwide Geohash channels'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  unawaited(showGeohashPickerSheet(context, c));
                },
              ),
              const Divider(height: 0.5, indent: 56),
              ListTile(
                leading: const Icon(Icons.help_outline_rounded, color: Color(0xFF34C759)),
                title: const Text('Show slash commands (/help)'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  unawaited(c.submitInput('/help'));
                },
              ),
              const Divider(height: 0.5, indent: 56),
              ListTile(
                leading: const Icon(Icons.menu_book_rounded, color: Color(0xFF007AFF)),
                title: const Text('How SheChat works'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  unawaited(showHowItWorksSheet(context));
                },
              ),
              const Divider(height: 0.5, indent: 56),
              ListTile(
                leading: const Icon(Icons.delete_outline, color: Color(0xFFFF3B30)),
                title: const Text('Clear room transcript (/clear)'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  unawaited(c.submitInput('/clear'));
                },
              ),
            ],
          ),
        ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final messages = c.messagesFor(widget.roomId);
    final title = c.roomTitle(widget.roomId).replaceFirst('@', '');
    final initial = title.isNotEmpty ? title[0].toUpperCase() : '#';
    final isDm = widget.roomId.startsWith('dm:');
    final subtitle = isDm
        ? 'Direct · encrypted'
        : (widget.roomId.startsWith('#geo-')
            ? 'Nostr Geohash · ${c.nostrRelayCount} relays'
            : (c.bleState == BleAdapterState.poweredOn
                ? 'Mesh · ${c.peers.length} peers'
                : 'Mesh · offline ready'));

    return Scaffold(
      backgroundColor: const Color(0xFFE9EEFB),
      body: Stack(
        children: [
          // Soft ambient gradients behind glass header & composer (matching Screen 3)
          const Positioned(
            right: -140,
            top: -100,
            child: _AmbientGlow(size: 420, color: Color(0x805A96FF)),
          ),
          const Positioned(
            left: -150,
            top: 360,
            child: _AmbientGlow(size: 440, color: Color(0x73FF8CBE)),
          ),
          const Positioned(
            right: -110,
            bottom: -100,
            child: _AmbientGlow(size: 400, color: Color(0x8064E6C8)),
          ),
          // Message list
          Positioned.fill(
            child: ListView.builder(
              controller: _scrollController,
              scrollCacheExtent: const ScrollCacheExtent.pixels(1400),
              addAutomaticKeepAlives: false,
              physics: const BouncingScrollPhysics(
                decelerationRate: ScrollDecelerationRate.fast,
                parent: AlwaysScrollableScrollPhysics(),
              ),
              padding: EdgeInsets.fromLTRB(
                14,
                MediaQuery.paddingOf(context).top + 72,
                14,
                MediaQuery.paddingOf(context).bottom + 84,
              ),
              itemCount: messages.length,
              itemBuilder: (ctx, idx) {
                final msg = messages[idx];
                final isLastOutgoing =
                    msg.isOutgoing && idx == messages.length - 1;
                return RepaintBoundary(
                  key: ValueKey<String>(msg.id),
                  child: _LiquidChatBubble(
                    message: msg,
                    showDeliveryStatus:
                        isLastOutgoing && c.deliveryReceiptsEnabled,
                    showSenderLabel: !isDm && !msg.isOutgoing && !msg.isSystem,
                    isPlayingAudio: msg.hasAttachment &&
                        c.playingAudioPath == msg.attachmentPath,
                    onTogglePlayAudio: msg.hasAttachment
                        ? () => unawaited(c.togglePlayAudio(msg.attachmentPath!))
                        : null,
                    onOpenAttachment: msg.hasAttachment
                        ? () => unawaited(
                              openAttachmentMessageViewer(context, c, msg),
                            )
                        : null,
                    isCashuClaimed: c.cashuWallet.isTokenClaimed,
                    onClaimCashu: (tok) => c.claimCashuToken(tok, roomId: widget.roomId),
                  ),
                );
              },
            ),
          ),
          // Floating Liquid Glass top bar
          Positioned(
            top: MediaQuery.paddingOf(context).top + 8,
            left: 14,
            right: 14,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                if (!widget.embeddedDesktop)
                  LiquidGlassTapButton(
                    width: 44,
                    height: 44,
                    glassStrength: c.glassTransparency,
                    semanticLabel: 'Back',
                    onTap: c.closeChat,
                    child: const Icon(
                      Icons.arrow_back_ios_new_rounded,
                      size: 19,
                      color: Color(0xFF007AFF),
                    ),
                  )
                else
                  const SizedBox(width: 4),
                Flexible(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    child: TripleTapPanicTrigger(
                      onPanicWipe: c.panicWipe,
                      child: LiquidGlassSurface(
                      height: 44,
                      borderRadius: 22,
                      glassStrength: c.glassTransparency,
                      padding: const EdgeInsets.fromLTRB(5, 0, 16, 0),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 34,
                            height: 34,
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
                                  fontWeight: FontWeight.w600,
                                  color: Colors.white,
                                  fontSize: 15,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 9),
                          Flexible(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w600,
                                    color: Colors.black,
                                    height: 1.1,
                                  ),
                                ),
                                Text(
                                  subtitle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 11.5,
                                    color: Color(0xCC3C3C43),
                                    height: 1.2,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    ),
                  ),
                ),
                LiquidGlassTapButton(
                  width: 44,
                  height: 44,
                  glassStrength: c.glassTransparency,
                  semanticLabel: 'Info',
                  onTap: () => unawaited(_showInfoSheet()),
                  child: const Icon(
                    Icons.info_outline_rounded,
                    size: 21,
                    color: Color(0xFF007AFF),
                  ),
                ),
              ],
            ),
          ),
          // Floating Liquid Glass composer bar
          Positioned(
            left: 14,
            right: 14,
            bottom: MediaQuery.paddingOf(context).bottom + 14,
            child: Row(
              children: [
                LiquidGlassTapButton(
                  width: 44,
                  height: 44,
                  glassStrength: c.glassTransparency,
                  semanticLabel: 'Actions',
                  onTap: () => unawaited(_showQuickActionsSheet()),
                  child: const Icon(
                    Icons.add_rounded,
                    size: 24,
                    color: Color(0xFF007AFF),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: LiquidGlassSurface(
                    height: 44,
                    borderRadius: 22,
                    glassStrength: c.glassTransparency,
                    padding: const EdgeInsets.fromLTRB(16, 0, 6, 0),
                    child: Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _inputController,
                            textInputAction: TextInputAction.send,
                            onSubmitted: (_) => unawaited(_send()),
                            style: const TextStyle(
                              fontSize: 17,
                              color: Colors.black,
                              letterSpacing: -0.37,
                            ),
                            decoration: const InputDecoration(
                              isDense: true,
                              border: InputBorder.none,
                              hintText: 'Message',
                              hintStyle: TextStyle(
                                fontSize: 17,
                                color: Color(0x9E3C3C43),
                              ),
                            ),
                          ),
                        ),
                        Semantics(
                          button: true,
                          label: c.isRecordingVoice
                              ? 'Stop recording'
                              : 'Voice note',
                          child: GestureDetector(
                            onTap: () {
                              HapticFeedback.lightImpact();
                              unawaited(c.toggleVoiceRecording(widget.roomId));
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 6),
                              child: Icon(
                                c.isRecordingVoice
                                    ? Icons.stop_circle_rounded
                                    : Icons.mic_none_rounded,
                                size: 22,
                                color: c.isRecordingVoice
                                    ? const Color(0xFFFF3B30)
                                    : const Color(0x9E3C3C43),
                              ),
                            ),
                          ),
                        ),
                        GestureDetector(
                          onTap: () {
                            HapticFeedback.lightImpact();
                            unawaited(_send());
                          },
                          child: Container(
                            width: 32,
                            height: 32,
                            decoration: const BoxDecoration(
                              shape: BoxShape.circle,
                              gradient: LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: <Color>[Color(0xFF409CFF), Color(0xFF006EF0)],
                              ),
                              boxShadow: <BoxShadow>[
                                BoxShadow(
                                  color: Color(0x590064E6),
                                  blurRadius: 12,
                                  offset: Offset(0, 4),
                                ),
                              ],
                            ),
                            child: const Icon(
                              Icons.arrow_upward_rounded,
                              size: 18,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _AmbientGlow extends StatelessWidget {
  const _AmbientGlow({required this.size, required this.color});

  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: RadialGradient(
            colors: <Color>[color, color.withValues(alpha: 0.0)],
            stops: const <double>[0.0, 0.68],
          ),
        ),
      ),
    );
  }
}

class _LiquidChatBubble extends StatelessWidget {
  const _LiquidChatBubble({
    required this.message,
    required this.showDeliveryStatus,
    required this.showSenderLabel,
    this.isPlayingAudio = false,
    this.onTogglePlayAudio,
    this.onOpenAttachment,
    this.isCashuClaimed,
    this.onClaimCashu,
  });

  final ChatMessage message;
  final bool showDeliveryStatus;
  final bool showSenderLabel;
  final bool isPlayingAudio;
  final VoidCallback? onTogglePlayAudio;
  final VoidCallback? onOpenAttachment;
  final bool Function(String rawToken)? isCashuClaimed;
  final Future<void> Function(String rawToken)? onClaimCashu;

  Widget _buildBubbleContent(bool isOutgoing) {
    final textColor = isOutgoing ? Colors.white : Colors.black;
    if (message.mediaKind == ChatMediaKind.image && message.hasAttachment) {
      final f = File(message.attachmentPath!);
      final sizeLabel = formatAttachmentSize(message.attachmentBytes);
      return GestureDetector(
        onTap: onOpenAttachment,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (f.existsSync())
              Stack(
                children: [
                  Hero(
                    tag: 'media-${message.id}',
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(14),
                      child: Image.file(
                        f,
                        width: 216,
                        height: 184,
                        fit: BoxFit.cover,
                      ),
                    ),
                  ),
                  Positioned(
                    right: 8,
                    bottom: 8,
                    child: Container(
                      width: 28,
                      height: 28,
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.48),
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(
                        Icons.open_in_full_rounded,
                        size: 15,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ],
              )
            else
              Container(
                width: 210,
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: (isOutgoing ? Colors.white : Colors.black)
                      .withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Row(
                  children: [
                    Icon(Icons.image_outlined, color: textColor, size: 22),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Tap to inspect image',
                        style: TextStyle(fontSize: 13.5, color: textColor),
                      ),
                    ),
                  ],
                ),
              ),
            if (message.fileName != null || sizeLabel.isNotEmpty) ...[
              const SizedBox(height: 5),
              Text(
                [
                  if (message.fileName != null) message.fileName!,
                  if (sizeLabel.isNotEmpty) sizeLabel,
                ].join(' · '),
                style: TextStyle(
                  fontSize: 12.5,
                  color: textColor.withValues(alpha: 0.85),
                ),
              ),
            ],
          ],
        ),
      );
    }

    if (message.mediaKind == ChatMediaKind.voice && message.hasAttachment) {
      return InkWell(
        onTap: onTogglePlayAudio,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              isPlayingAudio ? Icons.stop_circle_rounded : Icons.play_circle_fill_rounded,
              color: textColor,
              size: 28,
            ),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                isPlayingAudio ? 'Playing voice note…' : 'Voice note · Tap to play',
                style: TextStyle(
                  fontSize: 15.5,
                  fontWeight: FontWeight.w500,
                  color: textColor,
                ),
              ),
            ),
          ],
        ),
      );
    }

    if (message.mediaKind == ChatMediaKind.file) {
      final rawName = message.fileName ?? message.text;
      final sizeLabel = formatAttachmentSize(message.attachmentBytes);
      return InkWell(
        onTap: onOpenAttachment,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: (isOutgoing ? Colors.white : const Color(0xFF007AFF))
                      .withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(
                  Icons.description_rounded,
                  color: isOutgoing ? Colors.white : const Color(0xFF007AFF),
                  size: 20,
                ),
              ),
              const SizedBox(width: 10),
              Flexible(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      rawName,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: textColor,
                        letterSpacing: -0.2,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      sizeLabel.isNotEmpty
                          ? '$sizeLabel · Tap to open'
                          : 'Tap to open document',
                      style: TextStyle(
                        fontSize: 12,
                        color: textColor.withValues(alpha: 0.78),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              Icon(
                Icons.chevron_right_rounded,
                size: 18,
                color: textColor.withValues(alpha: 0.75),
              ),
            ],
          ),
        ),
      );
    }

    final cashuTokens = CashuWallet.extractTokens(message.text);
    if (cashuTokens.isNotEmpty) {
      final token = cashuTokens.first;
      final claimed = isCashuClaimed?.call(token.rawToken) ?? false;
      final mintHost = Uri.tryParse(token.mintUrl)?.host ?? token.mintUrl;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: (isOutgoing ? Colors.white : const Color(0xFF34C759))
                  .withValues(alpha: isOutgoing ? 0.16 : 0.12),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.bolt_rounded,
                      size: 18,
                      color: isOutgoing ? Colors.white : const Color(0xFF28A745),
                    ),
                    const SizedBox(width: 5),
                    Flexible(
                      child: Text(
                        '${token.totalAmount} sats · Cashu v${token.version == 'B' ? '4' : '3'}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: textColor,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  mintHost + (token.memo != null ? ' · ${token.memo}' : ''),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: textColor.withValues(alpha: 0.8),
                  ),
                ),
                const SizedBox(height: 8),
                if (isOutgoing)
                  Text(
                    'Bearer token sent',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: textColor.withValues(alpha: 0.9),
                    ),
                  )
                else if (claimed)
                  const Row(
                    children: [
                      Icon(Icons.check_circle_rounded, size: 16, color: Color(0xFF28A745)),
                      SizedBox(width: 4),
                      Text(
                        'Claimed into wallet',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFF28A745),
                        ),
                      ),
                    ],
                  )
                else
                  FilledButton.tonal(
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF34C759),
                      foregroundColor: Colors.white,
                      minimumSize: const Size(0, 32),
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
                    ),
                    onPressed: onClaimCashu == null
                        ? null
                        : () => unawaited(onClaimCashu!(token.rawToken)),
                    child: Text('Claim ${token.totalAmount} sats'),
                  ),
              ],
            ),
          ),
        ],
      );
    }

    return Text(
      message.text,
      style: TextStyle(
        fontSize: 17,
        height: 1.28,
        color: textColor,
        letterSpacing: -0.37,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (message.isSystem) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Center(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.55),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Text(
              message.text,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 12,
                color: Color(0xCC3C3C43),
                height: 1.3,
              ),
            ),
          ),
        ),
      );
    }

    final isOutgoing = message.isOutgoing;
    final deliveryLabel = switch (message.route) {
      DeliveryRoute.courierStoreAndForward =>
        message.isDelivered ? 'Delivered · Courier' : 'Queued · Mesh courier',
      DeliveryRoute.noiseDirect =>
        message.isDelivered ? 'Delivered' : 'Sent · E2EE',
      DeliveryRoute.nostrRelay => 'Sent · Nostr',
      DeliveryRoute.bleMesh => 'Sent · Mesh',
      DeliveryRoute.localSystem => '',
    };

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3.5),
      child: Column(
        crossAxisAlignment:
            isOutgoing ? CrossAxisAlignment.end : CrossAxisAlignment.start,
        children: [
          if (showSenderLabel)
            Padding(
              padding: const EdgeInsets.only(left: 12, bottom: 2),
              child: Text(
                message.senderNickname,
                style: const TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: Color(0xBF3C3C43),
                ),
              ),
            ),
          Container(
            constraints: const BoxConstraints(maxWidth: 268),
            padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 9),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.only(
                topLeft: const Radius.circular(20),
                topRight: const Radius.circular(20),
                bottomLeft: Radius.circular(isOutgoing ? 20 : 6),
                bottomRight: Radius.circular(isOutgoing ? 6 : 20),
              ),
              gradient: isOutgoing
                  ? const LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: <Color>[Color(0xFF2F9BFF), Color(0xFF007AFF)],
                    )
                  : null,
              color: isOutgoing ? null : Colors.white.withValues(alpha: 0.82),
              boxShadow: isOutgoing
                  ? null
                  : const <BoxShadow>[
                      BoxShadow(
                        color: Color(0x14141E46),
                        blurRadius: 2,
                        offset: Offset(0, 1),
                      ),
                    ],
            ),
            child: _buildBubbleContent(isOutgoing),
          ),
          if (showDeliveryStatus && deliveryLabel.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 3, right: 4),
              child: Text(
                deliveryLabel,
                style: const TextStyle(
                  fontSize: 12,
                  color: Color(0xCC3C3C43),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
