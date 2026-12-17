import 'package:shechat/app/shechat_controller.dart';
import 'package:shechat/core/cashu/cashu_wallet.dart';
import 'package:shechat/core/crypto/identity_keys.dart';
import 'package:shechat/core/crypto/local_vault.dart';
import 'package:shechat/core/mesh/media_qr_bridge.dart';
import 'package:shechat/core/mesh/mesh_router.dart';
import 'package:shechat/core/mesh/mesh_transport.dart';
import 'package:shechat/core/nostr/nostr_client.dart';
import 'package:shechat/core/perf/display_perf.dart';
import 'package:shechat/main.dart';
import 'package:shechat/ui/screens/chat_screen.dart';
import 'package:shechat/ui/screens/you_tab.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _TestPerms implements PermissionRequester {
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
  testWidgets(
    'renders side-by-side Split View on >=840px desktop and Cashu claim card',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final bus = InMemoryMeshBus();
      final controller = SheChatController(
        vault: LocalVault(store: InMemorySecretStore()),
        bleTransport: bus.createNode('DESKTOP-UI'),
        nostrPool: NostrRelayPool(relayUrls: const <String>[]),
        mediaQrBridge: MediaQrBridge(enablePlatformChannel: false),
        permissions: _TestPerms(),
        displayPerf: DisplayPerfMonitor(enablePlatformChannel: false),
        connectNostrOnStart: false,
      );
      await tester.runAsync(() => controller.initialize());

      await tester.pumpWidget(SheChatApp(controller: controller));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      await tester.enterText(find.byType(TextField), 'desktop-user');
      await tester.tap(find.text('Continue'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // Verify Sidebar (Nearby + Dock) AND embedded right-pane ChatScreen are BOTH visible
      expect(find.byType(ChatScreen), findsOneWidget);
      expect(find.text('PEOPLE AROUND YOU'), findsOneWidget);
      expect(find.byIcon(Icons.arrow_back_ios_new_rounded), findsNothing);

      // Switch sidebar tab to You -> verify Cashu/Blossom/PoW rows while ChatScreen stays open
      await tester.tap(find.text('You').last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(YouTab), findsOneWidget);
      expect(find.byType(ChatScreen), findsOneWidget);

      await tester.scrollUntilVisible(
        find.text('Geohash PoW difficulty'),
        200.0,
        scrollable: find.descendant(
          of: find.byType(YouTab),
          matching: find.byType(Scrollable),
        ),
      );
      await tester.pump();
      expect(find.textContaining('Cashu eCash'), findsOneWidget);
      expect(find.text('Blossom media relay'), findsOneWidget);
      expect(find.text('Geohash PoW difficulty'), findsOneWidget);

      // Receive incoming Cashu v4 token over mesh -> renders Claim button in right-pane bubble
      final sampleToken = CashuWallet.encodeCashuB(
        mintUrl: 'https://mint.minibits.cash/Bitcoin',
        proofs: const <CashuProof>[
          CashuProof(
            id: '009a1f293253e41e',
            amount: 21,
            secret: 'demo-secret',
            cHex: '0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798',
          ),
        ],
        memo: 'hello ecash',
      );
      final senderNode = bus.createNode('PEER-CASHU');
      bus.connect('DESKTOP-UI', 'PEER-CASHU');
      final peerRouter = MeshRouter(
        identity: await tester.runAsync(() => PeerIdentity.generate())
            as PeerIdentity,
        nickname: 'cashu-sender',
        bleTransport: senderNode,
        enableRelayJitter: false,
      );
      await tester.runAsync(() async {
        await peerRouter.start(connectNostr: false);
        await Future<void>.delayed(const Duration(milliseconds: 120));
        await peerRouter.sendChannelMessage(roomId: '#mesh', text: sampleToken);
        await Future<void>.delayed(const Duration(milliseconds: 180));
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.text('21 sats · Cashu v4'), findsOneWidget);
      expect(find.text('Claim 21 sats'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        await peerRouter.dispose();
        controller.dispose();
      });
    },
  );
}
