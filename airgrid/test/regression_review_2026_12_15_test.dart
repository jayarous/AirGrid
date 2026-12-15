// Regression tests for the 2026-12-15 code review (REVIEW-FINDINGS-2026-12-15).
// Each group names the finding it pins down.
import 'dart:async';
import 'dart:convert';

import 'package:airgrid/core/constants.dart';
import 'package:airgrid/core/crypto_service.dart';
import 'package:airgrid/core/rate_limiter.dart';
import 'package:airgrid/data/storage/known_contact_store.dart';
import 'package:airgrid/data/storage/local_report_store.dart';
import 'package:airgrid/data/transport/packet_fragmenter.dart';
import 'package:airgrid/domain/models/airgrid_message.dart';
import 'package:airgrid/domain/models/airgrid_packet.dart';
import 'package:airgrid/domain/models/known_contact.dart';
import 'package:airgrid/domain/models/local_report.dart';
import 'package:airgrid/domain/models/mesh_peer.dart';
import 'package:airgrid/domain/services/mesh_service.dart';
import 'package:airgrid/features/chat/chat_state.dart';
import 'package:airgrid/features/chat/walkie_session_controller.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

KnownContact _contact(
  String nodeId, {
  String key = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
  bool walkieAlwaysOn = false,
  bool isTrusted = false,
  DateTime? lastSeenAt,
}) => KnownContact(
  nodeId: nodeId,
  displayName: nodeId,
  publicKeyBase64: key,
  lastSeenAt: lastSeenAt ?? DateTime(2024, 1, 1),
  walkieAlwaysOn: walkieAlwaysOn,
  isTrusted: isTrusted,
);

LocalReport _report(String id) => LocalReport(
  timestamp: DateTime(2024, 1, 1, 12),
  reporterNodeId: 'local-node',
  reportedNodeId: id,
  reportedDisplayName: id,
  reason: ReportReason.spam,
);

AirGridPacket _bigPacket() => AirGridPacket(
  messageId: 'orig-1',
  senderNodeId: 'node-a',
  senderName: 'Alice',
  timestamp: DateTime(2025, 1, 1).toUtc().millisecondsSinceEpoch,
  content: 'X' * 9000,
  seenByNodes: const ['node-a'],
  hopLimit: 8,
);

void main() {
  group('#2 degenerate X25519 peer key', () {
    Future<CryptoService> localService() async {
      final kp = await X25519().newKeyPair();
      final pub = await kp.extractPublicKey();
      final priv = await kp.extractPrivateKeyBytes();
      final service = CryptoService();
      await service.loadLocalKeyPair(
        base64Encode(priv),
        base64Encode(pub.bytes),
      );
      return service;
    }

    test('an all-zero peer key cannot be used to encrypt', () async {
      final service = await localService();
      service.cacheKey('evil', base64Encode(List<int>.filled(32, 0)));
      expect(await service.encryptContent('hi', 'evil'), isNull);
    });

    test('a rejected key is not cached, so a valid key recovers', () async {
      final service = await localService();
      service.cacheKey('peer', base64Encode(List<int>.filled(32, 0)));
      expect(await service.encryptContent('hi', 'peer'), isNull);

      final good = await (await X25519().newKeyPair()).extractPublicKey();
      service.cacheKey('peer', base64Encode(good.bytes));
      expect(await service.encryptContent('hi', 'peer'), isNotNull);
    });

    test('an all-zero sender key never decrypts anything', () async {
      final service = await localService();
      final out = await service.decryptContent(
        base64Encode(List<int>.filled(40, 1)),
        base64Encode(List<int>.filled(32, 0)),
      );
      expect(out, isNull);
    });
  });

  group('#5 / #3 / #7 / #21 known contact store', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('one corrupt record keeps the rest and is quarantined', () async {
      final good = _contact('good').toJson();
      SharedPreferences.setMockInitialValues({
        'airgrid_known_contacts': jsonEncode([
          good,
          {'nodeId': 'broken'}, // missing required fields
        ]),
      });
      final store = await SharedPrefsKnownContactStore.create();
      expect(store.contacts.map((c) => c.nodeId), ['good']);

      await Future<void>.delayed(Duration.zero);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('airgrid_known_contacts_corrupt'), isNotNull);
      await store.dispose();
    });

    test('an unparseable blob is quarantined, not silently lost', () async {
      SharedPreferences.setMockInitialValues({
        'airgrid_known_contacts': 'not json at all',
      });
      final store = await SharedPrefsKnownContactStore.create();
      expect(store.contacts, isEmpty);
      await Future<void>.delayed(Duration.zero);
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getString('airgrid_known_contacts_corrupt'),
        'not json at all',
      );
      await store.dispose();
    });

    test(
      'a key change clears walkie always-on; a plain re-announce keeps it',
      () async {
        final store = InMemoryKnownContactStore();
        await store.upsert(
          _contact('n', walkieAlwaysOn: true, isTrusted: true),
        );

        await store.upsert(_contact('n')); // same key
        expect(store.isWalkieAlwaysOn('n'), isTrue);

        await store.upsert(
          _contact('n', key: 'BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB='),
        );
        expect(store.isWalkieAlwaysOn('n'), isFalse);
        await store.dispose();
      },
    );

    test('capacity evicts the stalest unflagged contacts only', () async {
      final store = InMemoryKnownContactStore();
      await store.upsert(
        _contact('trusted', isTrusted: true, lastSeenAt: DateTime(2000)),
      );
      for (var i = 0; i < kMaxKnownContacts + 5; i++) {
        await store.upsert(
          _contact(
            'n$i',
            lastSeenAt: DateTime(2024, 1, 1).add(Duration(minutes: i)),
          ),
        );
      }
      expect(store.contacts.length, kMaxKnownContacts);
      expect(store.contacts.any((c) => c.nodeId == 'trusted'), isTrue);
      expect(store.contacts.any((c) => c.nodeId == 'n0'), isFalse);
      await store.dispose();
    });

    test('upsert after dispose does not throw', () async {
      final store = InMemoryKnownContactStore();
      await store.dispose();
      await store.upsert(_contact('late'));
    });

    test('a rekeyed contact is not equal to its previous self', () {
      final a = _contact('n');
      final b = _contact(
        'n',
        key: 'BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=',
      );
      expect(a == b, isFalse);
      expect(a, _contact('n'));
    });
  });

  group('#6 report store', () {
    test('one corrupt entry does not wipe the others on add', () async {
      SharedPreferences.setMockInitialValues({
        'airgrid_local_reports': jsonEncode([
          _report('a').toJson(),
          {'garbage': true},
        ]),
      });
      final store = await SharedPrefsLocalReportStore.create();
      expect((await store.listAll()).map((r) => r.reportedNodeId), ['a']);

      await store.add(_report('b'));
      expect((await store.listAll()).map((r) => r.reportedNodeId), ['a', 'b']);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('airgrid_local_reports_corrupt'), isNotNull);
    });

    test('report count is capped, dropping the oldest', () async {
      SharedPreferences.setMockInitialValues({});
      final store = await SharedPrefsLocalReportStore.create();
      for (var i = 0; i < SharedPrefsLocalReportStore.maxReports + 3; i++) {
        await store.add(_report('r$i'));
      }
      final all = await store.listAll();
      expect(all.length, SharedPrefsLocalReportStore.maxReports);
      expect(all.first.reportedNodeId, 'r3');
    });
  });

  group('#18 fragment reassembly', () {
    test('a fragment claiming a different count is ignored, not a crash', () {
      final frags = PacketFragmenter.fragment(
        _bigPacket(),
        threshold: AirGridConstants.kFragmentThreshold,
      );
      expect(frags.length, greaterThan(1));
      final fragmenter = PacketFragmenter();
      expect(fragmenter.tryReassemble(frags[0]), isNull);

      final forged = frags[1].copyWith(fragmentCount: frags.length + 5);
      expect(() => fragmenter.tryReassemble(forged), returnsNormally);
      expect(fragmenter.tryReassemble(forged), isNull);

      // The honest fragments still complete the transfer.
      AirGridPacket? done;
      for (var i = 1; i < frags.length; i++) {
        done = fragmenter.tryReassemble(frags[i]) ?? done;
      }
      expect(done, isNotNull);
      expect(done!.content, 'X' * 9000);
    });

    test('a malformed base64 fragment does not throw', () {
      final frags = PacketFragmenter.fragment(
        _bigPacket(),
        threshold: AirGridConstants.kFragmentThreshold,
      );
      final fragmenter = PacketFragmenter();
      for (var i = 0; i < frags.length - 1; i++) {
        fragmenter.tryReassemble(frags[i]);
      }
      final bad = frags.last.copyWith(content: '!!!not base64!!!');
      expect(() => fragmenter.tryReassemble(bad), returnsNormally);
    });
  });

  group('#20 legacy packet', () {
    test('a packet without seenByNodes still decodes', () {
      final json = _bigPacket().toJson()..remove('seenByNodes');
      expect(AirGridPacket.fromJson(json).seenByNodes, isEmpty);
    });
  });

  group('#37 rate limiter clock', () {
    test('refill resumes after the clock moves backwards', () {
      var now = DateTime(2025, 1, 1, 12);
      final limiter = RateLimiter(
        burstCapacity: 1,
        tokensPerSecond: 1,
        clock: () => now,
      );
      expect(limiter.allow(), isTrue);
      expect(limiter.allow(), isFalse);

      now = now.subtract(const Duration(hours: 1)); // clock set back
      expect(limiter.allow(), isFalse); // re-anchors, no refill yet
      now = now.add(const Duration(seconds: 2));
      expect(limiter.allow(), isTrue); // refills from the new time
    });
  });

  group('#16 / #17 walkie session controller', () {
    final peer = MeshPeer(
      endpointId: 'ep',
      displayName: 'Bob',
      connectedAt: DateTime(2025),
      nodeId: 'bob',
    );

    ({WalkieSessionController controller, ChatState Function() state}) build({
      required Future<PrivateSendResult> Function() send,
      void Function()? onSend,
    }) {
      var state = const ChatState.initial().copyWith(peers: [peer]);
      final controller = WalkieSessionController(
        readState: () => state,
        writeState: (s) => state = s,
        sendPrivateMessage: (p, content, {allowPlaintextFallback = false}) {
          onSend?.call();
          return send();
        },
        isTrustedNode: (_) => false,
        isWalkieAlwaysOn: (_) => false,
      );
      return (controller: controller, state: () => state);
    }

    test('acceptInvite ignores an invite we sent ourselves', () async {
      var sends = 0;
      final h = build(
        send: () async => PrivateSendResult.sentEncrypted,
        onSend: () => sends++,
      );
      // Our own outgoing invite is pending.
      unawaited(h.controller.sendInvite(peer));
      await Future<void>.delayed(Duration.zero);
      sends = 0;

      expect(await h.controller.acceptInvite(), isFalse);
      expect(sends, 0);
      expect(h.state().walkie.sessionActivePeerNodeId, isNull);
    });

    test(
      'a failed invite send does not wipe an accept that landed meanwhile',
      () async {
        final gate = Completer<PrivateSendResult>();
        final h = build(send: () => gate.future);
        final invite = h.controller.sendInvite(peer);
        await Future<void>.delayed(Duration.zero);

        final sessionId = h.state().walkie.inviteSessionId!;
        // The peer's accept arrives while our send is still awaiting.
        h.controller.handleIncomingControlMessage(
          _fromBob(),
          WalkieControlMessage(action: 'accept', sessionId: sessionId),
        );
        expect(h.state().walkie.sessionActivePeerNodeId, 'bob');

        gate.complete(PrivateSendResult.failed);
        expect(await invite, isFalse);
        expect(h.state().walkie.sessionActivePeerNodeId, 'bob');
      },
    );
  });
}

AirGridMessage _fromBob() => AirGridMessage(
  id: 'm1',
  senderNodeId: 'bob',
  senderName: 'Bob',
  timestamp: DateTime(2025),
  content: '',
  isLocal: false,
  conversationType: 'private',
  peerNodeId: 'bob',
  peerName: 'Bob',
);
