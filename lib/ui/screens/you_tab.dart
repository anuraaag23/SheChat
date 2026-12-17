import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/shechat_controller.dart';
import '../../core/crypto/local_vault.dart';
import '../liquid_glass/liquid_glass_slider.dart';
import '../liquid_glass/liquid_glass_toggle.dart';
import 'how_it_works_sheet.dart';
import 'verify_qr_sheet.dart';

class YouTab extends StatelessWidget {
  const YouTab({super.key, required this.controller});

  final SheChatController controller;

  Future<void> _showEditNicknameDialog(BuildContext context) async {
    final ctrl = TextEditingController(text: controller.nickname);
    final updated = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        title: const Text(
          'Edit Nickname',
          style: TextStyle(fontWeight: FontWeight.w700, color: Colors.black),
        ),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          style: const TextStyle(color: Colors.black),
          decoration: const InputDecoration(hintText: 'Nickname'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFF007AFF)),
            onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (updated != null && updated.isNotEmpty) {
      await controller.setNickname(updated);
    }
  }

  Future<void> _showKeysDialog(BuildContext context) async {
    final summary = controller.debugIdentitySummary();
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        title: const Text(
          'Cryptographic Identity',
          style: TextStyle(fontWeight: FontWeight.w700, color: Colors.black),
        ),
        content: SingleChildScrollView(
          child: SelectableText(
            summary,
            style: const TextStyle(
              fontFamily: 'monospace',
              fontSize: 12,
              color: Colors.black87,
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: summary));
              Navigator.of(ctx).pop();
            },
            child: const Text('Copy JSON'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Future<void> _showCashuWalletDialog(BuildContext context) async {
    final c = controller;
    final tokenCtrl = TextEditingController();
    final mintCtrl = TextEditingController(text: c.cashuMintUrl);
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        title: Text(
          'Cashu Wallet · ${c.cashuBalanceSats} sats',
          style: const TextStyle(fontWeight: FontWeight.w700, color: Colors.black),
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: mintCtrl,
                decoration: const InputDecoration(
                  labelText: 'Preferred HTTPS Mint URL',
                  hintText: 'https://mint.minibits.cash/Bitcoin',
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: tokenCtrl,
                maxLines: 3,
                decoration: const InputDecoration(
                  labelText: 'Claim cashuA / cashuB Token',
                  hintText: 'Paste cashuA... or cashuB...',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              final nextMint = mintCtrl.text.trim();
              if (nextMint.isNotEmpty) {
                c.setCashuMintUrl(nextMint);
              }
              Navigator.of(ctx).pop();
            },
            child: const Text('Save Mint'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFF007AFF)),
            onPressed: () {
              final nextMint = mintCtrl.text.trim();
              if (nextMint.isNotEmpty) {
                c.setCashuMintUrl(nextMint);
              }
              final tok = tokenCtrl.text.trim();
              Navigator.of(ctx).pop();
              if (tok.isNotEmpty) {
                unawaited(c.claimCashuToken(tok));
              }
            },
            child: const Text('Claim'),
          ),
        ],
      ),
    );
    tokenCtrl.dispose();
    mintCtrl.dispose();
  }

  Future<void> _showPowDialog(BuildContext context) async {
    final c = controller;
    var outPow = c.powDifficulty;
    var inPow = c.minIncomingPowDifficulty;
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          backgroundColor: Colors.white,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
          title: const Text(
            'NIP-13 Proof-of-Work',
            style: TextStyle(fontWeight: FontWeight.w700, color: Colors.black),
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('Outgoing Geohash PoW bits:', style: TextStyle(fontSize: 13)),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                children: [0, 4, 8, 12]
                    .map(
                      (b) => ChoiceChip(
                        label: Text('${b}b'),
                        selected: outPow == b,
                        onSelected: (_) => setLocal(() => outPow = b),
                      ),
                    )
                    .toList(),
              ),
              const SizedBox(height: 12),
              const Text('Minimum incoming spam filter:', style: TextStyle(fontSize: 13)),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                children: [0, 4, 8, 12]
                    .map(
                      (b) => ChoiceChip(
                        label: Text('${b}b'),
                        selected: inPow == b,
                        onSelected: (_) => setLocal(() => inPow = b),
                      ),
                    )
                    .toList(),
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
              onPressed: () {
                c.setPowDifficulty(outPow);
                c.setMinIncomingPowDifficulty(inPow);
                Navigator.of(ctx).pop();
              },
              child: const Text('Apply'),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final idHex = c.identity?.peerIdHex.toUpperCase() ?? '00000000';
    final formattedId = idHex.length >= 8
        ? '${idHex.substring(0, 4)}…${idHex.substring(idHex.length - 4)}'
        : idHex;
    final initial = c.nickname.isNotEmpty
        ? c.nickname.substring(0, 1).toUpperCase()
        : 'A';

    return ListView(
      physics: const BouncingScrollPhysics(
        decelerationRate: ScrollDecelerationRate.fast,
        parent: AlwaysScrollableScrollPhysics(),
      ),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 144),
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 4),
          child: TripleTapPanicTrigger(
            onPanicWipe: c.panicWipe,
            child: const SizedBox(
              width: double.infinity,
              child: Padding(
                padding: EdgeInsets.symmetric(vertical: 6),
                child: Text(
                  'You',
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
        ),
        const SizedBox(height: 14),
        // Profile card (tap to view cryptographic identity keys)
        InkWell(
          onTap: () => unawaited(_showKeysDialog(context)),
          borderRadius: BorderRadius.circular(24),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(24),
            ),
            child: Row(
              children: [
                Container(
                  width: 60,
                  height: 60,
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
                        fontSize: 26,
                        fontWeight: FontWeight.w600,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        c.nickname,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w600,
                          color: Colors.black,
                        ),
                      ),
                      const SizedBox(height: 1),
                      Text(
                        'Peer ID $formattedId',
                        style: const TextStyle(
                          fontSize: 15,
                          color: Color(0xBF3C3C43),
                        ),
                      ),
                    ],
                  ),
                ),
                GestureDetector(
                  onTap: () => unawaited(showVerifyQrSheet(context, c)),
                  child: Container(
                    width: 32,
                    height: 32,
                    margin: const EdgeInsets.only(right: 8),
                    decoration: BoxDecoration(
                      color: const Color(0x1F007AFF),
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: const Icon(
                      Icons.qr_code_2_rounded,
                      size: 18,
                      color: Color(0xFF007AFF),
                    ),
                  ),
                ),
                GestureDetector(
                  onTap: () => unawaited(_showEditNicknameDialog(context)),
                  child: Container(
                    height: 32,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    decoration: BoxDecoration(
                      color: const Color(0x1F007AFF),
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: const Center(
                      child: Text(
                        'Edit',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFF007AFF),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        const _SectionLabel('PRIVACY AND MESH'),
        Container(
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(24),
          ),
          child: Column(
            children: [
              _ToggleRow(
                title: 'Relay for others',
                subtitle: 'Pass messages along the mesh',
                value: c.relayEnabled,
                onChanged: c.setRelayEnabled,
              ),
              const _InsetDivider(),
              _ToggleRow(
                title: 'Auto-delete messages',
                subtitle: 'Erase after 24 hours',
                value: c.autoDelete24h,
                onChanged: c.setAutoDelete24h,
              ),
              const _InsetDivider(),
              _ToggleRow(
                title: 'Delivery status',
                subtitle: 'Let people know you saw theirs',
                value: c.deliveryReceiptsEnabled,
                onChanged: c.setDeliveryReceiptsEnabled,
              ),
              const _InsetDivider(),
              _ToggleRow(
                title: 'Stealth mode',
                subtitle: 'RAM-only keys, auto-wipe storage',
                value: c.vaultMode == VaultMode.stealth,
                onChanged: (stealth) => unawaited(
                  c.setVaultMode(stealth ? VaultMode.stealth : VaultMode.everyday),
                ),
              ),
              const _InsetDivider(),
              _ToggleRow(
                title: 'Nostr online bridge',
                subtitle: 'Geohash & fallback DMs (${c.nostrRelayCount} online)',
                value: c.nostrEnabled,
                onChanged: (on) => unawaited(c.setNostrEnabled(on)),
              ),
              const _InsetDivider(),
              _ToggleRow(
                title: 'Tor onion routing',
                subtitle: c.torStatus.detail,
                value: c.torStatus.enabled,
                onChanged: (on) => unawaited(c.setTorEnabled(on)),
              ),
              const _InsetDivider(),
              _ToggleRow(
                title: 'Traffic obfuscation',
                subtitle: 'Periodic decoy cover traffic on mesh',
                value: c.coverTrafficEnabled,
                onChanged: c.setCoverTrafficEnabled,
              ),
              const _InsetDivider(),
              _ToggleRow(
                title: 'Battery saver BLE',
                subtitle: 'Low-duty scan schedule when idle',
                value: c.blePowerMode == 'saver',
                onChanged: (on) => unawaited(c.setBlePowerMode(on ? 'saver' : 'auto')),
              ),
            ],
          ),
        ),
        const _SectionLabel('APPEARANCE'),
        Container(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(24),
          ),
          child: Column(
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Expanded(
                    child: Text(
                      'Glass transparency',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 17, color: Colors.black),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '${(c.glassTransparency * 100).round()}%',
                    style: const TextStyle(
                      fontSize: 17,
                      color: Color(0xBF3C3C43),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              LiquidGlassSlider(
                value: c.glassTransparency,
                onChanged: c.setGlassTransparency,
              ),
            ],
          ),
        ),
        const _SectionLabel('ECASH & RELAY'),
        Container(
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(24),
          ),
          child: Column(
            children: [
              InkWell(
                onTap: () => unawaited(_showCashuWalletDialog(context)),
                borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Cashu eCash · ${c.cashuBalanceSats} sats',
                              style: const TextStyle(fontSize: 17, color: Colors.black),
                            ),
                            const SizedBox(height: 1),
                            Text(
                              Uri.tryParse(c.cashuMintUrl)?.host ?? c.cashuMintUrl,
                              style: const TextStyle(fontSize: 13, color: Color(0xBF3C3C43)),
                            ),
                          ],
                        ),
                      ),
                      Container(
                        height: 30,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        decoration: BoxDecoration(
                          color: const Color(0x1F34C759),
                          borderRadius: BorderRadius.circular(15),
                        ),
                        child: const Center(
                          child: Text(
                            'Claim',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              color: Color(0xFF28A745),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const _InsetDivider(),
              _ToggleRow(
                title: 'Blossom media relay',
                subtitle:
                    'Encrypted up to 10 MB (${Uri.tryParse(c.blossomServerUrl)?.host ?? c.blossomServerUrl})',
                value: c.blossomEnabled,
                onChanged: c.setBlossomEnabled,
              ),
              const _InsetDivider(),
              InkWell(
                onTap: () => unawaited(_showPowDialog(context)),
                borderRadius: const BorderRadius.vertical(bottom: Radius.circular(24)),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              'Geohash PoW difficulty',
                              style: TextStyle(fontSize: 17, color: Colors.black),
                            ),
                            const SizedBox(height: 1),
                            Text(
                              'Mine ${c.powDifficulty}-bit · filter ${c.minIncomingPowDifficulty}-bit incoming',
                              style: const TextStyle(fontSize: 13, color: Color(0xBF3C3C43)),
                            ),
                          ],
                        ),
                      ),
                      Container(
                        height: 30,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        decoration: BoxDecoration(
                          color: const Color(0x1F007AFF),
                          borderRadius: BorderRadius.circular(15),
                        ),
                        child: Center(
                          child: Text(
                            '${c.powDifficulty}b',
                            style: const TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              color: Color(0xFF007AFF),
                            ),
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
        const _SectionLabel('ABOUT'),
        Container(
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(24),
          ),
          child: Column(
            children: [
              InkWell(
                onTap: () => unawaited(showHowItWorksSheet(context)),
                borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
                child: const SizedBox(
                  height: 52,
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: 16),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text('How SheChat works', style: TextStyle(fontSize: 17, color: Colors.black)),
                        Icon(Icons.chevron_right_rounded, color: Color(0xBF3C3C43)),
                      ],
                    ),
                  ),
                ),
              ),
              const _InsetDivider(),
              InkWell(
                onTap: () => unawaited(_showKeysDialog(context)),
                child: const SizedBox(
                  height: 52,
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: 16),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text('Version', style: TextStyle(fontSize: 17, color: Colors.black)),
                        Text('1.0', style: TextStyle(fontSize: 17, color: Color(0xBF3C3C43))),
                      ],
                    ),
                  ),
                ),
              ),
              const _InsetDivider(),
              InkWell(
                onTap: () {
                  HapticFeedback.heavyImpact();
                  unawaited(c.panicWipe());
                },
                borderRadius: const BorderRadius.vertical(bottom: Radius.circular(24)),
                child: const SizedBox(
                  height: 52,
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: 16),
                    child: Row(
                      children: [
                        Text(
                          'Emergency wipe',
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w500,
                            color: Color(0xFFFF3B30),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.label);

  final String label;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 22, 16, 7),
      child: Text(
        label,
        style: const TextStyle(
          fontSize: 13,
          color: Color(0xBF3C3C43),
          letterSpacing: -0.1,
        ),
      ),
    );
  }
}

class _InsetDivider extends StatelessWidget {
  const _InsetDivider();

  @override
  Widget build(BuildContext context) {
    return const Padding(
      padding: EdgeInsets.only(left: 16),
      child: Divider(
        height: 0.5,
        thickness: 0.5,
        color: Color(0x4A3C3C43),
      ),
    );
  }
}

class _ToggleRow extends StatelessWidget {
  const _ToggleRow({
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
  });

  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(fontSize: 17, color: Colors.black),
                ),
                const SizedBox(height: 1),
                Text(
                  subtitle,
                  style: const TextStyle(
                    fontSize: 13,
                    color: Color(0xBF3C3C43),
                    letterSpacing: -0.1,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          LiquidGlassToggle(
            value: value,
            onChanged: onChanged,
            semanticLabel: title,
          ),
        ],
      ),
    );
  }
}
