import 'package:flutter/material.dart';

Future<void> showHowItWorksSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: const Color(0xFFF2F2F7),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (ctx) => DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.82,
      minChildSize: 0.5,
      maxChildSize: 0.94,
      builder: (_, scrollCtrl) => ListView(
        controller: scrollCtrl,
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
        children: [
          Center(
            child: Container(
              width: 38,
              height: 4.5,
              decoration: BoxDecoration(
                color: const Color(0x4D3C3C43),
                borderRadius: BorderRadius.circular(2.5),
              ),
            ),
          ),
          const SizedBox(height: 14),
          const Text(
            'How SheChat Works',
            style: TextStyle(
              fontSize: 26,
              fontWeight: FontWeight.w700,
              color: Colors.black,
            ),
          ),
          const SizedBox(height: 4),
          const Text(
            'Offline Bluetooth mesh + encrypted global relays — zero servers or accounts.',
            style: TextStyle(
              fontSize: 14,
              color: Color(0xBF3C3C43),
              height: 1.35,
            ),
          ),
          const SizedBox(height: 16),
          const _GuideCard(
            icon: Icons.sensors_rounded,
            color: Color(0xFF007AFF),
            title: '1. Nearby Radar (No Internet Needed)',
            body:
                'Keep Bluetooth ON on both phones and open the Nearby tab. Within a few seconds phones find each other automatically and appear on the radar. Tap any person to start a private Noise-encrypted chat.',
          ),
          const SizedBox(height: 10),
          const _GuideCard(
            icon: Icons.hub_rounded,
            color: Color(0xFF34C759),
            title: '2. Multi-Hop Mesh & Offline Courier',
            body:
                'Messages jump across nearby phones (up to 7 hops) even without cell signal or Wi-Fi. If a friend walks out of range, Courier mode seals your DM and lets moving phones carry it forward.',
          ),
          const SizedBox(height: 10),
          const _GuideCard(
            icon: Icons.public_rounded,
            color: Color(0xFF5856D6),
            title: '3. Worldwide Geohash, Tor & PoW Shield',
            body:
                'When online, open Channels and tap the Globe icon to join city or custom Geohash rooms across 346 Nostr relays with NIP-13 Proof-of-Work anti-spam. Tor onion routing turns ON automatically on Android (or detects local Tor ports 9050/9060/9150 on desktop).',
          ),
          const SizedBox(height: 10),
          const _GuideCard(
            icon: Icons.perm_media_rounded,
            color: Color(0xFFFF9500),
            title: '4. Blossom 10 MB Media & Cashu eCash',
            body:
                'Inside any chat, tap + to send AES-256-GCM encrypted photos or files (up to 10 MB via Blossom, 1 MB nearby via BLE), voice notes, or Cashu eCash tokens (/pay). Tap any photo for fullscreen zoom or tap documents to preview and save.',
          ),
          const SizedBox(height: 10),
          const _GuideCard(
            icon: Icons.verified_user_rounded,
            color: Color(0xFFFF3B30),
            title: '5. Verify QR, Stealth & Panic Wipe',
            body:
                'Scan a friend’s QR code to mark them cryptographically Verified. Enable Stealth mode in You for RAM-only storage, or triple-tap any tab title (Nearby, Chats, Channels, You) or the top title bar inside any chat to instantly erase everything.',
          ),
          const SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: const Color(0xFF007AFF),
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(22),
                ),
              ),
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text(
                'Got It',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

class _GuideCard extends StatelessWidget {
  const _GuideCard({
    required this.icon,
    required this.color,
    required this.title,
    required this.body,
  });

  final IconData icon;
  final Color color;
  final String title;
  final String body;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(22),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(icon, color: color, size: 21),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: Colors.black,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  body,
                  style: const TextStyle(
                    fontSize: 13.5,
                    height: 1.38,
                    color: Color(0xCC3C3C43),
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
