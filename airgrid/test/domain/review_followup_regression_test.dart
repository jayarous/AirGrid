// Regression tests for the highest-risk fixes from the 2026-12-15 review:
// spool double-send (#13), spooled-message expiry (#14), restore -> free (#8),
// and the persist-or-rollback helper used by the settings stores (#36).
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:airgrid/core/crypto_service.dart';
import 'package:airgrid/core/subscription_catalog.dart';
import 'package:airgrid/data/billing/play_billing_service.dart';
import 'package:airgrid/data/storage/local_identity_store.dart';
import 'package:airgrid/data/storage/prefs_write.dart';
import 'package:airgrid/data/transport/transport_codec.dart';
import 'package:airgrid/domain/models/airgrid_packet.dart';
import 'package:airgrid/domain/models/delivery_status.dart';
import 'package:airgrid/domain/models/entitlement.dart';
import 'package:airgrid/domain/models/known_contact.dart';
import 'package:airgrid/domain/services/mesh_service.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/crypto_identity.dart';
import '../helpers/fake_transport.dart';
import '../helpers/mesh_harness.dart';
import '../helpers/test_node_ids.dart';

/// Holds the first send of the spooled packet open until [release], so a second
/// flush can start while the first is still in flight.
class _GatedTransport extends FakeTransport {
  final _gate = Completer<void>();
  var _held = false;

  void release() => _gate.complete();

  @override
  Future<void> sendToEndpoints(
    Iterable<String> endpointIds,
    Uint8List bytes,
  ) async {
    if (!_held &&
        endpointIds.contains('ep-target') &&
        TransportCodec.decode(bytes)?.messageId == 'spool-once') {
      _held = true;
      await _gate.future;
    }
    return super.sendToEndpoints(endpointIds, bytes);
  }
}

class _FakeIap implements InAppPurchase {
  final controller = StreamController<List<PurchaseDetails>>.broadcast();

  @override
  Stream<List<PurchaseDetails>> get purchaseStream => controller.stream;

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<void> restorePurchases({String? applicationUserName}) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

PurchaseDetails _purchase(PurchaseStatus status, {String? product}) {
  return PurchaseDetails(
    purchaseID: 'order-1',
    productID: product ?? SubscriptionCatalog.productId,
    verificationData: PurchaseVerificationData(
      localVerificationData: 'local',
      serverVerificationData: 'server-token',
      source: 'google_play',
    ),
    transactionDate: null,
    status: status,
  );
}

void main() {
  group('#13 / #14 spool', () {
    late FakeMeshHarness harness;
    setUp(() => harness = FakeMeshHarness());
    tearDown(() => harness.dispose());

    KnownContact contactFor(CryptoTestIdentity ident) => KnownContact(
      nodeId: ident.nodeId,
      displayName: ident.displayName,
      publicKeyBase64: ident.publicKeyBase64,
      lastSeenAt: DateTime.now(),
    );

    test('overlapping flushes send a spooled packet only once', () async {
      SharedPreferences.setMockInitialValues({
        'airgrid_node_id': testNodeId('local'),
        'airgrid_display_name': 'Local',
      });
      FlutterSecureStorage.setMockInitialValues({});
      final identity = await LocalIdentityStore.create();
      final targetId = testNodeId('target');

      final transport = _GatedTransport();
      final mesh = AirGridMeshService(
        transport,
        identity,
        CryptoService(),
        jitterOverrideMs: 0,
      );
      addTearDown(mesh.dispose);

      transport.connectPeer('ep-sender');
      await Future<void>.delayed(Duration.zero);

      // Spool an encrypted private packet for a recipient who is offline.
      final pkt = AirGridPacket(
        messageId: 'spool-once',
        senderNodeId: testNodeId('remote'),
        senderName: 'Remote',
        timestamp: DateTime.now().millisecondsSinceEpoch,
        content: 'base64ciphertext==',
        seenByNodes: [testNodeId('remote')],
        hopLimit: 8,
        conversationType: 'private',
        encryptionVersion: 1,
        recipientNodeId: targetId,
      );
      transport.receiveBytes('ep-sender', TransportCodec.encode(pkt));
      await Future<void>.delayed(Duration.zero);

      // The recipient connects: flush #1 starts and its send is held open.
      transport.connectPeer('ep-target', nodeId: targetId);
      await Future<void>.delayed(Duration.zero);

      // Their key announce starts flush #2 while #1 is still in flight. Before
      // the fix both read the same entry and both sent it.
      transport.receiveBytes(
        'ep-target',
        TransportCodec.encode(
          AirGridPacket(
            messageId: 'ka-target',
            senderNodeId: targetId,
            senderName: 'Target',
            timestamp: DateTime.now().millisecondsSinceEpoch,
            content: '',
            seenByNodes: [targetId],
            hopLimit: 8,
            packetType: 'key_announce',
            senderPublicKey: base64Encode(List<int>.filled(32, 9)),
          ),
        ),
      );
      await Future<void>.delayed(Duration.zero);

      transport.release();
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      final deliveries = transport.sentPayloads.where(
        (p) =>
            p.endpoints.contains('ep-target') &&
            TransportCodec.decode(p.bytes)?.messageId == 'spool-once',
      );
      expect(deliveries, hasLength(1));
    });

    test('a spooled message that expires is reported as failed', () async {
      var now = DateTime(2026, 1, 1, 12);
      final identA = await CryptoTestIdentity.generate('Alice');
      final identC = await CryptoTestIdentity.generate('Carol');
      final identD = await CryptoTestIdentity.generate('Dave');
      final nodeA = await harness.addNode(identA, spoolClock: () => now);
      nodeA.crypto.cacheKey(identC.nodeId, identC.publicKeyBase64);
      nodeA.crypto.cacheKey(identD.nodeId, identD.publicKeyBase64);
      final contactC = contactFor(identC);
      final contactD = contactFor(identD);
      await nodeA.store.upsert(contactC);
      await nodeA.store.upsert(contactD);

      final statuses = <({String messageId, DeliveryStatus status})>[];
      final sub = nodeA.service.statusStream.listen(statuses.add);

      await nodeA.service.sendPrivateMessageToContact(contactC, 'will expire');
      await Future<void>.delayed(Duration.zero);
      expect(statuses.map((s) => s.status), contains(DeliveryStatus.queued));
      final expiringId = statuses
          .firstWhere((s) => s.status == DeliveryStatus.queued)
          .messageId;
      expect(
        statuses.any((s) => s.status == DeliveryStatus.failed),
        isFalse,
        reason: 'not failed while still within the TTL',
      );

      // Past the TTL, the next spool operation expires it.
      now = now.add(const Duration(hours: 25));
      await nodeA.service.sendPrivateMessageToContact(contactD, 'later');
      await Future<void>.delayed(Duration.zero);

      expect(
        statuses.any(
          (s) => s.messageId == expiringId && s.status == DeliveryStatus.failed,
        ),
        isTrue,
      );
      await sub.cancel();
    });
  });

  group('#8 restore does not downgrade on an unrelated batch', () {
    test('a cancelled-purchase batch leaves the restore pending', () async {
      final iap = _FakeIap();
      final service = PlayBillingService(iap: iap)..start();
      addTearDown(() async {
        await service.dispose();
        await iap.controller.close();
      });

      Entitlement? result;
      var completed = false;
      unawaited(
        service.queryEntitlement().then((e) {
          result = e;
          completed = true;
        }),
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      // Not "no subscription": just a cancelled purchase passing through.
      iap.controller.add([_purchase(PurchaseStatus.canceled)]);
      await Future<void>.delayed(Duration.zero);
      expect(completed, isFalse, reason: 'must keep waiting, not resolve free');

      // An unrelated product's purchase is equally uninformative.
      iap.controller.add([
        _purchase(PurchaseStatus.purchased, product: 'some_other_product'),
      ]);
      await Future<void>.delayed(Duration.zero);
      expect(completed, isFalse);

      // The real replay then resolves it.
      iap.controller.add([_purchase(PurchaseStatus.restored)]);
      await Future<void>.delayed(Duration.zero);
      expect(completed, isTrue);
      expect(result?.tier, EntitlementTier.plus);
    });

    test('an empty replay still means free', () async {
      final iap = _FakeIap();
      final service = PlayBillingService(iap: iap)..start();
      addTearDown(() async {
        await service.dispose();
        await iap.controller.close();
      });

      Entitlement? result;
      unawaited(service.queryEntitlement().then((e) => result = e));
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      iap.controller.add(const []);
      await Future<void>.delayed(Duration.zero);
      expect(result?.tier, EntitlementTier.free);
    });
  });

  group('#36 applyThenPersist', () {
    test('keeps the new value when the write succeeds', () async {
      var value = 1;
      await applyThenPersist(
        apply: () => value = 2,
        rollback: () => value = 1,
        persist: () async => true,
      );
      expect(value, 2);
    });

    test('is already applied while the write is in flight', () async {
      var value = 1;
      final gate = Completer<bool>();
      final done = applyThenPersist(
        apply: () => value = 2,
        rollback: () => value = 1,
        persist: () => gate.future,
      );
      expect(value, 2);
      gate.complete(true);
      await done;
    });

    test('rolls back and throws when the write reports false', () async {
      var value = 1;
      await expectLater(
        applyThenPersist(
          apply: () => value = 2,
          rollback: () => value = 1,
          persist: () async => false,
        ),
        throwsStateError,
      );
      expect(value, 1);
    });

    test('rolls back and rethrows when the write throws', () async {
      var value = 1;
      await expectLater(
        applyThenPersist(
          apply: () => value = 2,
          rollback: () => value = 1,
          persist: () async => throw Exception('disk'),
        ),
        throwsException,
      );
      expect(value, 1);
    });
  });
}
