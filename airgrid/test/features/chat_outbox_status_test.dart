// What the chat shows for messages waiting on an out-of-range contact.
import 'package:airgrid/core/crypto_service.dart';
import 'package:airgrid/core/play_services_bridge.dart';
import 'package:airgrid/data/storage/battery_settings_store.dart';
import 'package:airgrid/data/storage/chat_list_preferences_store.dart';
import 'package:airgrid/data/storage/known_contact_store.dart';
import 'package:airgrid/data/storage/local_identity_store.dart';
import 'package:airgrid/data/storage/local_report_store.dart';
import 'package:airgrid/data/storage/message_repository.dart';
import 'package:airgrid/data/storage/outbox_store.dart';
import 'package:airgrid/data/storage/privacy_settings_store.dart';
import 'package:airgrid/data/storage/public_walkie_settings_store.dart';
import 'package:airgrid/domain/models/airgrid_message.dart';
import 'package:airgrid/domain/models/delivery_status.dart';
import 'package:airgrid/domain/models/known_contact.dart';
import 'package:airgrid/domain/services/mesh_service.dart';
import 'package:airgrid/features/chat/chat_controller.dart';
import 'package:airgrid/features/chat/message_bubble.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/crypto_identity.dart';
import '../helpers/fake_services.dart';
import '../helpers/fake_transport.dart';

const _me = '22222222-2222-4222-8222-222222222222';

class _History implements MessageRepository {
  _History(this.messages);
  final List<AirGridMessage> messages;

  @override
  Future<void> clearAll() async {}
  @override
  Future<List<AirGridMessage>> loadRecent({int limit = 1000}) async => messages;
  @override
  Future<int> prune({
    required int maxMessages,
    required Duration maxAge,
  }) async => 0;
  @override
  Future<void> save(AirGridMessage message) async {}
  @override
  Future<void> updateStatus(String messageId, DeliveryStatus status) async {}
  @override
  Future<void> markPrivateThreadRead(String peerNodeId) async {}
}

AirGridMessage _message(
  String id,
  DeliveryStatus status, {
  String kind = 'text',
}) => AirGridMessage(
  id: id,
  senderNodeId: _me,
  senderName: 'Me',
  content: 'hello',
  timestamp: DateTime.now(),
  isLocal: true,
  conversationType: 'private',
  peerNodeId: 'carol',
  peerName: 'Carol',
  deliveryStatus: status,
  messageKind: kind,
);

void main() {
  late InMemoryOutboxStore outbox;
  late KnownContact carol;

  setUp(() async {
    outbox = InMemoryOutboxStore();
    final identity = await CryptoTestIdentity.generate('Carol');
    carol = KnownContact(
      nodeId: identity.nodeId,
      displayName: 'Carol',
      publicKeyBase64: identity.publicKeyBase64,
      lastSeenAt: DateTime.now(),
    );
  });

  Future<ProviderContainer> start({
    List<AirGridMessage> history = const [],
  }) async {
    SharedPreferences.setMockInitialValues({
      'airgrid_node_id': _me,
      'airgrid_display_name': 'Me',
    });
    FlutterSecureStorage.setMockInitialValues({});
    final identity = await LocalIdentityStore.create();
    final crypto = CryptoService();
    await crypto.loadLocalKeyPair(
      identity.privateKeyBase64!,
      identity.publicKeyBase64!,
    );
    final contacts = InMemoryKnownContactStore();
    await contacts.upsert(carol);
    final container = ProviderContainer(
      overrides: [
        localIdentityStoreProvider.overrideWithValue(identity),
        messageRepositoryProvider.overrideWithValue(_History(history)),
        outboxStoreProvider.overrideWithValue(outbox),
        transportServiceProvider.overrideWithValue(FakeTransport()),
        playServicesProvider.overrideWithValue(
          FakePlayServices(const PlayServicesStatus.available()),
        ),
        foregroundServiceProvider.overrideWithValue(FakeForegroundService()),
        cryptoServiceProvider.overrideWithValue(crypto),
        knownContactStoreProvider.overrideWithValue(contacts),
        localReportStoreProvider.overrideWithValue(InMemoryLocalReportStore()),
        privacySettingsStoreProvider.overrideWithValue(
          InMemoryPrivacySettingsStore(),
        ),
        publicWalkieSettingsStoreProvider.overrideWithValue(
          InMemoryPublicWalkieSettingsStore(),
        ),
        chatListPreferencesStoreProvider.overrideWithValue(
          InMemoryChatListPreferencesStore(),
        ),
        batterySettingsStoreProvider.overrideWithValue(
          InMemoryBatterySettingsStore(),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(chatControllerProvider.notifier).startMesh();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    return container;
  }

  Future<PrivateSendResult> sendTo(ProviderContainer c) => c
      .read(chatControllerProvider.notifier)
      .sendPrivateMessageToContact(carol, 'hello');

  test('a bubble left waiting with nothing in the outbox shows as failed, '
      'and one still held stays waiting after a restart', () async {
    final first = await start();
    expect(await sendTo(first), PrivateSendResult.queued);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final held = first.read(chatControllerProvider).messages.single;
    expect(held.deliveryStatus, DeliveryStatus.queued);
    await first.read(chatControllerProvider.notifier).stopMesh();

    final second = await start(
      history: [held, _message('lost', DeliveryStatus.queued)],
    );
    final statuses = {
      for (final m in second.read(chatControllerProvider).messages)
        m.id: m.deliveryStatus,
    };
    expect(statuses[held.id], DeliveryStatus.queued);
    expect(statuses['lost'], DeliveryStatus.failed);
  });

  test('clearing chats cancels waiting messages', () async {
    final c = await start();
    await sendTo(c);
    expect(outbox.entries, hasLength(1));
    await c.read(chatControllerProvider.notifier).clearAllChats();
    await Future<void>.delayed(Duration.zero);
    expect(outbox.entries, isEmpty);
  });

  test('blocking a contact cancels messages waiting for them', () async {
    final c = await start();
    await sendTo(c);
    await c.read(chatControllerProvider.notifier).blockUser(carol.nodeId);
    await Future<void>.delayed(Duration.zero);
    expect(outbox.entries, isEmpty);
  });

  group('message bubble', () {
    Future<void> pump(WidgetTester tester, DeliveryStatus status) =>
        tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Scaffold(
                body: MessageBubble(message: _message('m', status)),
              ),
            ),
          ),
        );

    testWidgets('says who a waiting message is waiting for', (tester) async {
      await pump(tester, DeliveryStatus.queued);
      expect(find.text('Waiting for Carol to be in range'), findsOneWidget);
      expect(find.byIcon(Icons.schedule_send_rounded), findsOneWidget);
    });

    testWidgets('says plainly when a message was not delivered', (
      tester,
    ) async {
      await pump(tester, DeliveryStatus.failed);
      expect(find.text('Not delivered'), findsOneWidget);
    });

    testWidgets('adds no note to a sent message', (tester) async {
      await pump(tester, DeliveryStatus.sent);
      expect(find.textContaining('Waiting'), findsNothing);
      expect(find.text('Not delivered'), findsNothing);
    });
  });
}
