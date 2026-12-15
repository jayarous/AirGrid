import 'package:airgrid/data/updates/play_update_service.dart';
import 'package:airgrid/domain/services/update_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeApi implements PlayUpdateApi {
  _FakeApi(this.info);

  UpdateAvailability info;
  Object? checkError;
  bool flexibleAccepted = true;
  int flexibleCalls = 0;
  int immediateCalls = 0;
  int completeCalls = 0;

  @override
  Future<UpdateAvailability> check() async {
    if (checkError != null) throw checkError!;
    return info;
  }

  @override
  Future<bool> startFlexible() async {
    flexibleCalls++;
    return flexibleAccepted;
  }

  @override
  Future<bool> performImmediate() async {
    immediateCalls++;
    return true;
  }

  @override
  Future<void> completeFlexible() async => completeCalls++;
}

const _available = UpdateAvailability(
  isAvailable: true,
  flexibleAllowed: true,
  immediateAllowed: true,
);

void main() {
  group('UpdatePolicy.decide', () {
    test('nothing available means nothing to do', () {
      expect(UpdatePolicy.decide(UpdateAvailability.none), UpdateAction.none);
    });

    test('a fresh optional update is flexible', () {
      expect(
        UpdatePolicy.decide(
          const UpdateAvailability(
            isAvailable: true,
            flexibleAllowed: true,
            immediateAllowed: true,
            stalenessDays: 2,
          ),
        ),
        UpdateAction.flexible,
      );
    });

    test('an update that has waited too long becomes immediate', () {
      expect(
        UpdatePolicy.decide(
          const UpdateAvailability(
            isAvailable: true,
            flexibleAllowed: true,
            immediateAllowed: true,
            stalenessDays: UpdatePolicy.mandatoryAfterDays,
          ),
        ),
        UpdateAction.immediate,
      );
    });

    test('a critical priority is immediate straight away', () {
      expect(
        UpdatePolicy.decide(
          const UpdateAvailability(
            isAvailable: true,
            flexibleAllowed: true,
            immediateAllowed: true,
            priority: UpdatePolicy.mandatoryPriority,
          ),
        ),
        UpdateAction.immediate,
      );
    });

    test('a mandatory update that only allows flexible is still offered', () {
      expect(
        UpdatePolicy.decide(
          const UpdateAvailability(
            isAvailable: true,
            flexibleAllowed: true,
            stalenessDays: 30,
          ),
        ),
        UpdateAction.flexible,
      );
    });

    test('an update the store will not allow is dropped', () {
      expect(
        UpdatePolicy.decide(const UpdateAvailability(isAvailable: true)),
        UpdateAction.none,
      );
    });
  });

  group('UpdatePolicy.isInDeclineCooldown', () {
    final now = DateTime(2026, 1, 10);

    test('never declined is not in cooldown', () {
      expect(
        UpdatePolicy.isInDeclineCooldown(lastDeclinedAt: null, now: now),
        isFalse,
      );
    });

    test('declined yesterday is in cooldown', () {
      expect(
        UpdatePolicy.isInDeclineCooldown(
          lastDeclinedAt: now.subtract(const Duration(days: 1)),
          now: now,
        ),
        isTrue,
      );
    });

    test('declined a week ago is out of cooldown', () {
      expect(
        UpdatePolicy.isInDeclineCooldown(
          lastDeclinedAt: now.subtract(const Duration(days: 7)),
          now: now,
        ),
        isFalse,
      );
    });

    test('a clock set back does not silence prompts forever', () {
      expect(
        UpdatePolicy.isInDeclineCooldown(
          lastDeclinedAt: now.add(const Duration(days: 30)),
          now: now,
        ),
        isFalse,
      );
    });
  });

  group('PlayUpdateService', () {
    late SharedPreferences prefs;
    var now = DateTime(2026, 1, 10);

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
      now = DateTime(2026, 1, 10);
    });

    PlayUpdateService build(_FakeApi api) =>
        PlayUpdateService(api: api, prefs: prefs, clock: () => now);

    test('no update does nothing', () async {
      final api = _FakeApi(UpdateAvailability.none);
      final service = build(api);
      await service.checkForUpdate();
      expect(api.flexibleCalls + api.immediateCalls, 0);
      expect(service.updateReady.value, isFalse);
    });

    test('an accepted flexible update marks the update ready', () async {
      final api = _FakeApi(_available);
      final service = build(api);
      await service.checkForUpdate();
      expect(api.flexibleCalls, 1);
      expect(service.updateReady.value, isTrue);
    });

    test(
      'a declined flexible update is not re-offered during cooldown',
      () async {
        final api = _FakeApi(_available)..flexibleAccepted = false;
        final service = build(api);
        await service.checkForUpdate();
        expect(service.updateReady.value, isFalse);

        now = now.add(const Duration(days: 1));
        await service.checkForUpdate();
        expect(api.flexibleCalls, 1);

        now = now.add(const Duration(days: 5));
        await service.checkForUpdate();
        expect(api.flexibleCalls, 2);
      },
    );

    test('a mandatory update ignores the cooldown', () async {
      final api = _FakeApi(
        const UpdateAvailability(
          isAvailable: true,
          flexibleAllowed: true,
          immediateAllowed: true,
          priority: 5,
        ),
      );
      await prefs.setInt(
        'airgrid_update_declined_at',
        now.millisecondsSinceEpoch,
      );
      await build(api).checkForUpdate();
      expect(api.immediateCalls, 1);
    });

    test('an update downloaded on an earlier run is reported ready', () async {
      final api = _FakeApi(
        const UpdateAvailability(isAvailable: true, alreadyDownloaded: true),
      );
      final service = build(api);
      await service.checkForUpdate();
      expect(service.updateReady.value, isTrue);
      expect(api.flexibleCalls, 0);
    });

    test('a store error is swallowed', () async {
      final api = _FakeApi(_available)..checkError = Exception('not from Play');
      final service = build(api);
      await expectLater(service.checkForUpdate(), completes);
      expect(service.updateReady.value, isFalse);
    });

    test('installDownloadedUpdate asks Play to complete the update', () async {
      final api = _FakeApi(_available);
      await build(api).installDownloadedUpdate();
      expect(api.completeCalls, 1);
    });
  });
}
