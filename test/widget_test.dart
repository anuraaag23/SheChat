import 'dart:convert';
import 'dart:typed_data';

import 'package:shechat/app/shechat_controller.dart';
import 'package:shechat/core/crypto/identity_keys.dart';
import 'package:shechat/core/crypto/local_vault.dart';
import 'package:shechat/core/mesh/media_qr_bridge.dart';
import 'package:shechat/core/mesh/mesh_router.dart';
import 'package:shechat/core/mesh/mesh_transport.dart';
import 'package:shechat/core/nostr/nostr_client.dart';
import 'package:shechat/core/perf/display_perf.dart';
import 'package:shechat/main.dart';
import 'package:shechat/ui/screens/media_viewer_screen.dart';
import 'package:shechat/ui/screens/you_tab.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _AlwaysGrantedPermissions implements PermissionRequester {
  @override
  Future<bool> hasBlePermissions() async => true;

  @override
  Future<bool> requestBlePermissions() async => true;

  @override
  Future<bool> requestCameraPermission() async => true;

  @override
  Future<bool> requestMicrophonePermission() async => true;

  @override
  Future<bool> requestNotificationPermission() async => true;
}

void main() {
  testWidgets('navigates Liquid Glass Welcome -> Nearby -> Channels -> Chat -> You -> Emergency wipe', (tester) async {
    final bus = InMemoryMeshBus();
    final controller = SheChatController(
      vault: LocalVault(store: InMemorySecretStore()),
      bleTransport: bus.createNode('UI-TEST-NODE'),
      nostrPool: NostrRelayPool(relayUrls: const <String>[]),
      permissions: _AlwaysGrantedPermissions(),
      mediaQrBridge: MediaQrBridge(enablePlatformChannel: false),
      displayPerf: DisplayPerfMonitor(enablePlatformChannel: false),
      connectNostrOnStart: false,
    );
    await controller.initialize();
    final initialPeerId = controller.identity!.peerIdHex;

    await tester.pumpWidget(SheChatApp(controller: controller));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    // 1. Welcome screen
    expect(find.text('Welcome to\nSheChat'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'anurag');
    await tester.tap(find.text('Continue'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(controller.nickname, 'anurag');

    // 2. Nearby screen + Liquid Glass dock (no extra Hz pill clutter)
    expect(find.text('Nearby'), findsWidgets);
    expect(find.text('PEOPLE AROUND YOU'), findsOneWidget);
    expect(find.textContaining('Hz'), findsNothing);

    // 3. Channels tab -> segmented control + open #mesh chat
    await tester.tap(find.text('Channels').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('All'), findsOneWidget);
    expect(find.text('Joined'), findsOneWidget);
    expect(find.text('Locked'), findsOneWidget);

    await tester.tap(find.text('Locked'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('All'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    await tester.tap(find.text('mesh').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // 4. Send message inside Liquid Glass Chat screen
    await tester.enterText(find.byType(TextField), 'hello liquid mesh');
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      controller.messagesFor('#mesh').any((m) => m.text == 'hello liquid mesh'),
      isTrue,
    );

    // Back button returns from Chat to Channels
    await tester.tap(find.byIcon(Icons.arrow_back_ios_new_rounded));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // 5. You tab -> verify clean settings, privacy toggles & no extra rows -> Emergency wipe
    await tester.tap(find.text('You').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Auto-delete messages'), findsOneWidget);
    expect(find.text('Delivery status'), findsOneWidget);
    expect(find.text('Tor onion routing'), findsOneWidget);
    expect(find.text('Traffic obfuscation'), findsOneWidget);
    expect(find.text('Battery saver BLE'), findsOneWidget);
    expect(find.text('Display refresh'), findsNothing);
    expect(find.text('Cryptographic keys'), findsNothing);

    await tester.tap(find.bySemanticsLabel('Auto-delete messages'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(controller.autoDelete24h, isTrue);

    await tester.tap(find.bySemanticsLabel('Delivery status'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(controller.deliveryReceiptsEnabled, isFalse);

    await tester.scrollUntilVisible(
      find.text('Glass transparency'),
      200.0,
      scrollable: find.descendant(
        of: find.byType(YouTab),
        matching: find.byType(Scrollable),
      ),
    );
    await tester.pump();
    expect(find.text('Glass transparency'), findsOneWidget);

    final scrollable = find.descendant(
      of: find.byType(YouTab),
      matching: find.byType(Scrollable),
    );
    await tester.scrollUntilVisible(
      find.text('Emergency wipe'),
      200.0,
      scrollable: scrollable,
    );
    await tester.drag(scrollable, const Offset(0, -140));
    await tester.pump();
    await tester.tap(find.text('Emergency wipe'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(controller.identity!.peerIdHex, isNot(initialPeerId));
    expect(find.text('Welcome to\nSheChat'), findsOneWidget);

    // 6. Verify triple-tap header panic wipe trigger directly
    await tester.enterText(find.byType(TextField), 'anurag2');
    await tester.tap(find.text('Continue'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final secondPeerId = controller.identity!.peerIdHex;
    final nearbyTitle = find.text('Nearby').first;
    await tester.tap(nearbyTitle);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(nearbyTitle);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(nearbyTitle);
    await tester.pump(const Duration(milliseconds: 500));
    expect(controller.identity!.peerIdHex, isNot(secondPeerId));
    expect(find.text('Welcome to\nSheChat'), findsOneWidget);

    // 7. Verify triple-tap panic wipe from inside an open ChatScreen header pill
    await tester.enterText(find.byType(TextField), 'anurag3');
    await tester.tap(find.text('Continue'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Chats').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.text('#mesh').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    final thirdPeerId = controller.identity!.peerIdHex;
    final roomHeader = find.text('#mesh').first;
    await tester.tap(roomHeader);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(roomHeader);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(roomHeader);
    await tester.pump(const Duration(milliseconds: 500));
    expect(controller.identity!.peerIdHex, isNot(thirdPeerId));
    expect(find.text('Welcome to\nSheChat'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
  });

  testWidgets('opens fullscreen image viewer, document viewer with text preview, and How It Works guide', (tester) async {
    final bus = InMemoryMeshBus();
    final tA = bus.createNode('MEDIA-UI-A');
    final tB = bus.createNode('MEDIA-UI-B');
    bus.connect('MEDIA-UI-A', 'MEDIA-UI-B');

    final controller = SheChatController(
      vault: LocalVault(store: InMemorySecretStore()),
      bleTransport: tA,
      nostrPool: NostrRelayPool(relayUrls: const <String>[]),
      mediaQrBridge: MediaQrBridge(enablePlatformChannel: false),
      permissions: _AlwaysGrantedPermissions(),
      displayPerf: DisplayPerfMonitor(enablePlatformChannel: false),
      connectNostrOnStart: false,
    );
    final rPeer = MeshRouter(
      identity: await PeerIdentity.generate(),
      nickname: 'sender-peer',
      bleTransport: tB,
      enableRelayJitter: false,
    );
    await tester.runAsync(() async {
      await controller.initialize();
      await controller.completeOnboarding('viewer-tester');
      await rPeer.start(connectNostr: false);
      await Future<void>.delayed(const Duration(milliseconds: 120));
    });

    // 1x1 transparent PNG bytes
    final pngBytes = Uint8List.fromList(<int>[
      0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
      0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
      0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
      0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
      0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
      0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
    ]);

    await tester.pumpWidget(SheChatApp(controller: controller));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    // Open #mesh chat from Chats tab
    await tester.tap(find.text('Chats').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.text('#mesh').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    // Inject sent photo & document cleanly via controller attachment API
    await tester.runAsync(() async {
      await controller.sendAttachment(
        roomId: '#mesh',
        fileName: 'snapshot.png',
        mimeType: 'image/png',
        bytes: pngBytes,
      );
      await controller.sendAttachment(
        roomId: '#mesh',
        fileName: '../../../notes.txt',
        mimeType: 'text/plain',
        bytes: Uint8List.fromList(utf8.encode('SheChat offline guide notes')),
      );
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // Tap photo thumbnail -> opens fullscreen zoomable image viewer
    await tester.ensureVisible(find.textContaining('snapshot.png').first);
    await tester.tap(find.textContaining('snapshot.png').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(FullscreenImageViewerScreen), findsOneWidget);
    expect(find.byType(InteractiveViewer), findsOneWidget);
    expect(find.bySemanticsLabel('Save image'), findsOneWidget);
    expect(find.bySemanticsLabel('Open image in app'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Close image viewer'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump(const Duration(milliseconds: 350));

    // Tap sanitized document bubble -> opens DocumentViewerScreen with text preview & actions
    await tester.ensureVisible(find.text('notes.txt').first);
    await tester.tap(find.text('notes.txt').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byType(DocumentViewerScreen), findsOneWidget);
    expect(find.text('Open with App'), findsOneWidget);
    expect(find.text('Save File'), findsOneWidget);
    expect(find.textContaining('SheChat offline guide notes'), findsOneWidget);
    await tester.pageBack();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump(const Duration(milliseconds: 350));

    // Verify received image & document from peer ALSO open cleanly
    await tester.runAsync(() async {
      await rPeer.sendFileOrVoiceMessage(
        roomId: '#mesh',
        fileName: 'received_photo.png',
        mimeType: 'image/png',
        bytes: pngBytes,
      );
      await rPeer.sendFileOrVoiceMessage(
        roomId: '#mesh',
        fileName: '../../../received_doc.txt',
        mimeType: 'text/plain',
        bytes: Uint8List.fromList(utf8.encode('Received document payload')),
      );
      await Future<void>.delayed(const Duration(milliseconds: 250));
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      controller.messagesFor('#mesh').any((m) => m.fileName == 'received_photo.png'),
      isTrue,
    );
    expect(
      controller.messagesFor('#mesh').any((m) => m.fileName == 'received_doc.txt'),
      isTrue,
    );
    await tester.drag(find.byType(ListView).first, const Offset(0, -400));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    await tester.ensureVisible(find.textContaining('received_photo.png').first);
    await tester.tap(find.textContaining('received_photo.png').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byType(FullscreenImageViewerScreen), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Close image viewer'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump(const Duration(milliseconds: 350));

    await tester.drag(find.byType(ListView).first, const Offset(0, -300));
    await tester.pump();
    await tester.ensureVisible(find.text('received_doc.txt').first);
    await tester.tap(find.text('received_doc.txt').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byType(DocumentViewerScreen), findsOneWidget);
    expect(find.textContaining('Received document payload'), findsOneWidget);
    await tester.pageBack();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump(const Duration(milliseconds: 350));

    // Open How SheChat works from You tab
    await tester.tap(find.byIcon(Icons.arrow_back_ios_new_rounded));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('You').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    await tester.scrollUntilVisible(
      find.text('How SheChat works'),
      200.0,
      scrollable: find.descendant(
        of: find.byType(YouTab),
        matching: find.byType(Scrollable),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('How SheChat works'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('How SheChat Works'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Got It'),
      200.0,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.pump();
    await tester.tap(find.text('Got It'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      await rPeer.dispose();
      await controller.panicWipe();
      controller.dispose();
    });
  });
}
