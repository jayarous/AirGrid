// Messages to an out-of-range contact wait in the outbox instead of being
// dropped after seconds or reported as sent when only a neighbour has a copy.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:airgrid/core/constants.dart';
import 'package:airgrid/data/storage/outbox_store.dart';
import 'package:airgrid/data/transport/transport_codec.dart';
import 'package:airgrid/domain/models/airgrid_message.dart';
import 'package:airgrid/domain/models/airgrid_packet.dart';
import 'package:airgrid/domain/models/delivery_status.dart';
import 'package:airgrid/domain/models/known_contact.dart';
import 'package:airgrid/domain/models/media_attachment.dart';
import 'package:airgrid/domain/services/mesh_service.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/crypto_identity.dart';
import '../helpers/fake_transport.dart';
import '../helpers/mesh_harness.dart';

class _BrokenTransport extends FakeTransport {
  bool broken = false;

  @override
  Future<void> sendToEndpoints(
    Iterable<String> endpointIds,
    Uint8List bytes,
  ) async {
    if (broken) throw StateError('link down');
    return super.sendToEndpoints(endpointIds, bytes);
  }
}

KnownContact _contact(CryptoTestIdentity id) => KnownContact(
  nodeId: id.nodeId,
  displayName: id.displayName,
  publicKeyBase64: id.publicKeyBase64,
  lastSeenAt: DateTime.now(),
);

AudioAttachmentPayload _audio(String source) => AudioAttachmentPayload(
  transferId: 'clip',
  mimeType: 'audio/mp4',
  byteLength: 3,
  durationMs: 1000,
  source: source,
  dataBase64: base64Encode([1, 2, 3]),
);

void main() {
  late FakeMeshHarness harness;
  late CryptoTestIdentity alice, bob, carol;
  late DateTime now;
  late InMemoryOutboxStore store;
  late List<DeliveryStatus> statuses;

  setUp(() async {
    harness = FakeMeshHarness();
    alice = await CryptoTestIdentity.generate('Alice');
    bob = await CryptoTestIdentity.generate('Bob');
    carol = await CryptoTestIdentity.generate('Carol');
    now = DateTime.now();
    store = InMemoryOutboxStore();
    statuses = [];
  });

  tearDown(() => harness.dispose());

  Future<FakeMeshNode> addAlice({
    FakeTransport? transport,
    CryptoTestIdentity? identity,
  }) async {
    final node = await harness.addNode(
      identity ?? alice,
      spoolClock: () => now,
      outboxStore: store,
      transport: transport,
    );
    node.service.statusStream.listen((e) => statuses.add(e.status));
    await node.store.upsert(_contact(carol));
    return node;
  }

  Future<List<AirGridMessage>> addCarol() async {
    final received = <AirGridMessage>[];
    final node = await harness.addNode(carol);
    node.service.messageStream.listen(received.add);
    return received;
  }

  Future<String> queue(FakeMeshNode node, String text) async {
    final result = await node.service.sendPrivateMessageToContact(
      _contact(carol),
      text,
    );
    expect(result, PrivateSendResult.queued);
    await Future<void>.delayed(Duration.zero);
    return store.entries.values.last.statusMessageId;
  }

  test('a message waits for hours and arrives when the phones meet', () async {
    final a = await addAlice();
    final id = await queue(a, 'see you at six');
    expect(statuses, [DeliveryStatus.queued]);

    now = now.add(const Duration(hours: 23));
    final received = await addCarol();
    await harness.connect(alice.nodeId, carol.nodeId);
    await harness.settle();

    expect(received.map((m) => m.content), ['see you at six']);
    expect(statuses, [
      DeliveryStatus.queued,
      DeliveryStatus.sent,
      DeliveryStatus.delivered,
    ]);
    expect(store.entries, isEmpty);
    expect(a.service.isInOutbox(id), isFalse);
  });

  test('several waiting messages all arrive, in order', () async {
    final a = await addAlice();
    for (final text in ['one', 'two', 'three']) {
      now = now.add(const Duration(seconds: 1));
      await queue(a, text);
    }
    final received = await addCarol();
    await harness.connect(alice.nodeId, carol.nodeId);
    await Future<void>.delayed(AirGridConstants.kSpoolFlushGap * 4);
    await harness.settle();
    expect(received.map((m) => m.content), ['one', 'two', 'three']);
  });

  test('a message that runs out of time is reported as failed', () async {
    final a = await addAlice();
    final id = await queue(a, 'too late');
    now = now.add(AirGridConstants.kOutboxTtl + const Duration(minutes: 1));

    final received = await addCarol();
    await harness.connect(alice.nodeId, carol.nodeId);

    expect(received, isEmpty);
    expect(statuses, [DeliveryStatus.queued, DeliveryStatus.failed]);
    expect(a.service.outboxStatusOf(id), DeliveryStatus.failed);
    expect(store.entries, isEmpty);
  });

  test('a copy held by a neighbour does not count as sent', () async {
    final a = await addAlice();
    await harness.addNode(bob);
    await harness.connect(alice.nodeId, bob.nodeId);
    final id = await queue(a, 'via bob?');
    await harness.settle();
    expect(statuses, [DeliveryStatus.queued]);
    expect(a.service.isInOutbox(id), isTrue);

    // Bob leaves without ever meeting Carol; Alice still delivers it herself.
    await harness.disconnect(alice.nodeId, bob.nodeId);
    final received = await addCarol();
    await harness.connect(alice.nodeId, carol.nodeId);
    await harness.settle();
    expect(received.map((m) => m.content), ['via bob?']);
  });

  test('a neighbour is offered each message only once', () async {
    final a = await addAlice();
    await harness.addNode(bob);
    final id = await queue(a, 'once');

    int offers() => a.transport.sentPayloads
        .where((p) => TransportCodec.decode(p.bytes)?.messageId == id)
        .length;

    // Connect without settle(), which clears the recorded payloads.
    a.transport.connectPeer('ep-bob', nodeId: bob.nodeId);
    await Future<void>.delayed(const Duration(seconds: 5));
    expect(offers(), 1);
    await Future<void>.delayed(const Duration(seconds: 5));
    expect(offers(), 1, reason: 'the 4 s flush timer must not repeat it');
  });

  test("the recipient's receipt through a neighbour ends the wait", () async {
    final a = await addAlice();
    await harness.addNode(bob);
    final received = await addCarol();
    await harness.connect(alice.nodeId, bob.nodeId);
    await harness.connect(bob.nodeId, carol.nodeId);
    final id = await queue(a, 'relayed');
    await harness.settle();

    expect(received.map((m) => m.content), ['relayed']);
    expect(statuses.last, DeliveryStatus.delivered);
    expect(a.service.isInOutbox(id), isFalse);
    expect(store.entries, isEmpty);
  });

  for (final claimed in ['recipient', 'neighbour']) {
    test('a forged receipt naming the $claimed is ignored', () async {
      final a = await addAlice();
      final b = await harness.addNode(bob);
      await harness.connect(alice.nodeId, bob.nodeId);
      final id = await queue(a, 'do not lose me');

      final encrypted = claimed == 'neighbour';
      final receipt = AirGridPacket(
        messageId: 'forged',
        senderNodeId: encrypted ? bob.nodeId : carol.nodeId,
        senderName: 'x',
        timestamp: DateTime.now().millisecondsSinceEpoch,
        content: encrypted
            ? (await b.crypto.encryptContent(id, alice.nodeId))!
            : id,
        seenByNodes: [bob.nodeId],
        hopLimit: 8,
        packetType: 'delivery_receipt',
        senderPublicKey: encrypted ? bob.publicKeyBase64 : null,
        receiptMessageId: encrypted ? null : id,
        encryptionVersion: encrypted ? 1 : null,
        conversationType: 'private',
        recipientNodeId: alice.nodeId,
      );
      Future<void> forge() async {
        a.transport.receiveBytes(
          harness.epId(alice.nodeId, bob.nodeId),
          TransportCodec.encode(receipt),
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      await forge();
      expect(a.service.isInOutbox(id), isTrue);
      expect(statuses, isNot(contains(DeliveryStatus.delivered)));
    });
  }

  test('a waiting message survives a restart, encrypted on disk', () async {
    final a = await addAlice();
    final id = await queue(a, 'top secret');
    final bytes = store.entries.values.single.packetBytes;
    expect(latin1.decode(bytes), isNot(contains('top secret')));
    await a.service.dispose();

    final restarted = await addAlice();
    await restarted.service.restoreOutbox();
    expect(restarted.service.outboxStatusOf(id), DeliveryStatus.queued);

    final received = await addCarol();
    await harness.connect(alice.nodeId, carol.nodeId);
    await harness.settle();
    expect(received.map((m) => m.content), ['top secret']);
    expect(store.entries, isEmpty);
  });

  test('messages from a previous identity are dropped on restart', () async {
    final a = await addAlice();
    await queue(a, 'old me');
    await a.service.dispose();

    final other = await CryptoTestIdentity.generate('Alice again');
    final b = await addAlice(identity: other);
    await b.service.restoreOutbox();
    await Future<void>.delayed(Duration.zero);
    expect(store.entries, isEmpty);
  });

  test('a message locked to an old key of the contact fails', () async {
    final a = await addAlice();
    await queue(a, 'old key');
    final saved = store.entries.values.single;
    await a.service.dispose();
    store.entries[saved.packetId] = StoredOutboxEntry(
      packetId: saved.packetId,
      statusMessageId: saved.statusMessageId,
      queuedAt: saved.queuedAt,
      packetBytes: saved.packetBytes,
      recipientKeyBase64: bob.publicKeyBase64,
    );

    final restarted = await addAlice();
    await restarted.service.restoreOutbox();
    final received = await addCarol();
    await harness.connect(alice.nodeId, carol.nodeId);
    await harness.settle();
    expect(received, isEmpty);
    expect(statuses.last, DeliveryStatus.failed);
  });

  test('live walkie clips are held for seconds, voice notes stay', () async {
    final a = await addAlice();
    for (final source in [
      AudioAttachmentPayload.sourceWalkie,
      AudioAttachmentPayload.sourceVoiceNote,
    ]) {
      final result = await a.service.sendPrivateAudioToContact(
        _contact(carol),
        _audio(source),
        messageId: source,
      );
      expect(result, PrivateSendResult.queued);
    }
    expect(store.entries.values.map((e) => e.statusMessageId), [
      AudioAttachmentPayload.sourceVoiceNote,
    ]);

    now = now.add(const Duration(seconds: 16));
    await harness.addNode(bob);
    final received = await addCarol();
    await harness.connect(alice.nodeId, carol.nodeId);
    await harness.settle();
    expect(received.map((m) => m.mediaTransferId), hasLength(1));
    expect(statuses, contains(DeliveryStatus.failed));
  });

  test('only messages that ask to be queued wait for a dropped link', () async {
    final transport = _BrokenTransport();
    final a = await addAlice(transport: transport);
    await addCarol();
    await harness.connect(alice.nodeId, carol.nodeId);
    final peer = a.service.peers.single;
    transport.broken = true;

    expect(
      await a.service.sendPrivateMessage(peer, 'walkie invite'),
      PrivateSendResult.failed,
    );
    expect(
      await a.service.sendPrivateMessage(
        peer,
        'chat',
        queueIfUnreachable: true,
      ),
      PrivateSendResult.queued,
    );
    expect(store.entries, hasLength(1));
  });

  test('cancelling for one contact leaves the others waiting', () async {
    final a = await addAlice();
    await a.store.upsert(_contact(bob));
    final toCarol = await queue(a, 'for carol');
    await a.service.sendPrivateMessageToContact(_contact(bob), 'for bob');

    await a.service.cancelOutbox(recipientNodeId: carol.nodeId);
    await Future<void>.delayed(Duration.zero);
    expect(a.service.isInOutbox(toCarol), isFalse);
    expect(store.entries, hasLength(1));

    await a.service.cancelOutbox();
    await Future<void>.delayed(Duration.zero);
    expect(store.entries, isEmpty);
  });

  group('FileOutboxStore', () {
    late Directory dir;
    late FileOutboxStore files;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('outbox_test');
      files = FileOutboxStore(() async => dir);
    });
    tearDown(() => dir.delete(recursive: true));

    StoredOutboxEntry entry(String id, {int size = 4}) => StoredOutboxEntry(
      packetId: id,
      statusMessageId: 'bubble-$id',
      queuedAt: DateTime.fromMillisecondsSinceEpoch(1000),
      packetBytes: Uint8List(size)..fillRange(0, size, 7),
      recipientKeyBase64: 'key',
    );

    test('round-trips an entry larger than a database row allows', () async {
      await files.save(entry('big', size: 3 * 1024 * 1024));
      final loaded = (await FileOutboxStore(() async => dir).loadAll()).single;
      expect(loaded.packetId, 'big');
      expect(loaded.statusMessageId, 'bubble-big');
      expect(loaded.recipientKeyBase64, 'key');
      expect(loaded.queuedAt.millisecondsSinceEpoch, 1000);
      expect(loaded.packetBytes, hasLength(3 * 1024 * 1024));
      expect(loaded.packetBytes.every((b) => b == 7), isTrue);
    });

    test('a removal issued during a save wins', () async {
      final save = files.save(entry('x'));
      await files.remove('x');
      await save;
      expect(await files.loadAll(), isEmpty);
    });

    test('damaged and half-written files are skipped and removed', () async {
      await files.save(entry('good'));
      await File('${dir.path}/bad.msg').writeAsBytes([0, 0]);
      await File('${dir.path}/half.msg.tmp').writeAsBytes([1]);
      expect((await files.loadAll()).map((e) => e.packetId), ['good']);
      expect(dir.listSync(), hasLength(1));
    });

    test('an id cannot escape the outbox folder', () async {
      await files.save(entry('../../evil'));
      expect(dir.listSync(), hasLength(1));
    });
  });

  test('status order: waiting, failure and late receipts', () {
    expect(
      canAdvanceStatus(DeliveryStatus.queued, DeliveryStatus.failed),
      isTrue,
    );
    expect(
      canAdvanceStatus(DeliveryStatus.queued, DeliveryStatus.sent),
      isTrue,
    );
    expect(
      canAdvanceStatus(DeliveryStatus.sent, DeliveryStatus.queued),
      isFalse,
    );
    expect(
      canAdvanceStatus(DeliveryStatus.failed, DeliveryStatus.delivered),
      isTrue,
    );
    expect(
      canAdvanceStatus(DeliveryStatus.failed, DeliveryStatus.queued),
      isFalse,
    );
  });
}
