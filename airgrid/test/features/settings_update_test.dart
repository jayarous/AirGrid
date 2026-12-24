import 'package:airgrid/core/crypto_service.dart';
import 'package:airgrid/core/mesh_permissions.dart';
import 'package:airgrid/core/play_services_bridge.dart';
import 'package:airgrid/data/storage/battery_settings_store.dart';
import 'package:airgrid/data/storage/chat_list_preferences_store.dart';
import 'package:airgrid/data/storage/known_contact_store.dart';
import 'package:airgrid/data/storage/local_identity_store.dart';
import 'package:airgrid/data/storage/local_report_store.dart';
import 'package:airgrid/data/storage/privacy_settings_store.dart';
import 'package:airgrid/data/storage/public_walkie_settings_store.dart';
import 'package:airgrid/domain/services/update_service.dart';
import 'package:airgrid/features/chat/chat_controller.dart';
import 'package:airgrid/features/settings/settings_screen.dart';
import 'package:airgrid/features/updates/update_providers.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/fake_services.dart';
import '../helpers/fake_transport.dart';

class _Permissions extends MeshPermissions {
  const _Permissions();

  @override
  Future<MeshPermissionsSnapshot> checkStatuses() async =>
      MeshPermissionsSnapshot({
        for (final permission in MeshPermissions.allPermissions)
          permission: PermissionStatus.granted,
      });
}

class _Updates extends NoUpdateService {
  _Updates(this.result);

  final UpdateCheckResult result;
  final _isReady = ValueNotifier<bool>(false);
  int installs = 0;

  @override
  ValueListenable<bool> get updateReady => _isReady;

  @override
  Future<UpdateCheckResult> checkNow() async {
    _isReady.value = result == UpdateCheckResult.ready;
    return result;
  }

  @override
  Future<void> installDownloadedUpdate() async => installs++;
}

void main() {
  Future<_Updates> tapCheck(
    WidgetTester tester,
    UpdateCheckResult result,
  ) async {
    SharedPreferences.setMockInitialValues({
      'airgrid_node_id': 'local-node',
      'airgrid_display_name': 'Me',
    });
    FlutterSecureStorage.setMockInitialValues({});
    final identity = await LocalIdentityStore.create();
    final updates = _Updates(result);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          updateServiceProvider.overrideWithValue(updates),
          localIdentityStoreProvider.overrideWithValue(identity),
          transportServiceProvider.overrideWithValue(FakeTransport()),
          cryptoServiceProvider.overrideWithValue(CryptoService()),
          meshPermissionsProvider.overrideWithValue(const _Permissions()),
          playServicesProvider.overrideWithValue(
            FakePlayServices(const PlayServicesStatus.available()),
          ),
          foregroundServiceProvider.overrideWithValue(FakeForegroundService()),
          knownContactStoreProvider.overrideWithValue(
            InMemoryKnownContactStore(),
          ),
          localReportStoreProvider.overrideWithValue(
            InMemoryLocalReportStore(),
          ),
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
        child: const MaterialApp(home: SettingsScreen()),
      ),
    );
    final row = find.text('Check for updates');
    await tester.scrollUntilVisible(
      row,
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(row);
    await tester.pumpAndSettle();
    return updates;
  }

  testWidgets('says when the app is up to date', (tester) async {
    await tapCheck(tester, UpdateCheckResult.upToDate);
    expect(find.text('AirGrid is up to date.'), findsOneWidget);
    expect(find.text('Open Play'), findsNothing);
  });

  testWidgets('says when it could not check, and offers Google Play', (
    tester,
  ) async {
    await tapCheck(tester, UpdateCheckResult.unavailable);
    expect(find.textContaining("Couldn't check for updates"), findsOneWidget);
    expect(find.text('Open Play'), findsOneWidget);
  });

  testWidgets('a downloaded update can be installed from the row', (
    tester,
  ) async {
    final updates = await tapCheck(tester, UpdateCheckResult.ready);
    expect(find.text('Update ready'), findsOneWidget);
    expect(updates.installs, 0);
    await tester.tap(find.text('Update ready'));
    await tester.pumpAndSettle();
    expect(updates.installs, 1);
  });
}
