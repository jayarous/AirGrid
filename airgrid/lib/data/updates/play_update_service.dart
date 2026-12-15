import 'package:airgrid/core/logger.dart';
import 'package:airgrid/domain/services/update_service.dart';
import 'package:flutter/foundation.dart';
import 'package:in_app_update/in_app_update.dart' as iau;
import 'package:shared_preferences/shared_preferences.dart';

/// The slice of the Play in-app-update API this app uses.
///
/// Exists so [PlayUpdateService]'s orchestration can be tested without a
/// device. The only implementation that touches the plugin is
/// [InAppUpdatePlayApi].
abstract class PlayUpdateApi {
  Future<UpdateAvailability> check();

  /// Starts a flexible update. The future completes when the download has
  /// finished. Returns false when the user declined.
  Future<bool> startFlexible();

  /// Runs a blocking update. Returns false when the user declined.
  Future<bool> performImmediate();

  Future<void> completeFlexible();
}

class InAppUpdatePlayApi implements PlayUpdateApi {
  const InAppUpdatePlayApi();

  @override
  Future<UpdateAvailability> check() async {
    final info = await iau.InAppUpdate.checkForUpdate();
    return UpdateAvailability(
      isAvailable:
          info.updateAvailability == iau.UpdateAvailability.updateAvailable,
      flexibleAllowed: info.flexibleUpdateAllowed,
      immediateAllowed: info.immediateUpdateAllowed,
      stalenessDays: info.clientVersionStalenessDays,
      priority: info.updatePriority,
      alreadyDownloaded: info.installStatus == iau.InstallStatus.downloaded,
    );
  }

  @override
  Future<bool> startFlexible() async =>
      await iau.InAppUpdate.startFlexibleUpdate() ==
      iau.AppUpdateResult.success;

  @override
  Future<bool> performImmediate() async =>
      await iau.InAppUpdate.performImmediateUpdate() ==
      iau.AppUpdateResult.success;

  @override
  Future<void> completeFlexible() => iau.InAppUpdate.completeFlexibleUpdate();
}

/// Google Play implementation of [UpdateService].
///
/// **The only file allowed to import `in_app_update`.** Deliberately a thin
/// shell: the rules live in [UpdatePolicy].
///
/// AirGrid has no server, so this cannot push a notification to a closed app.
/// It asks Play, on launch, whether a newer version is live and offers it then.
/// Offline, or for a build not installed from Play, the check simply fails and
/// is ignored.
class PlayUpdateService implements UpdateService {
  PlayUpdateService({
    PlayUpdateApi api = const InAppUpdatePlayApi(),
    SharedPreferences? prefs,
    DateTime Function()? clock,
  }) : _api = api,
       _prefs = prefs,
       _clock = clock ?? DateTime.now;

  static const _declinedAtKey = 'airgrid_update_declined_at';

  final PlayUpdateApi _api;
  final SharedPreferences? _prefs;
  final DateTime Function() _clock;
  final ValueNotifier<bool> _ready = ValueNotifier<bool>(false);
  bool _checking = false;

  @override
  ValueListenable<bool> get updateReady => _ready;

  @override
  Future<void> checkForUpdate() async {
    if (_checking) return;
    _checking = true;
    try {
      final info = await _api.check();

      if (info.alreadyDownloaded) {
        // Downloaded on an earlier run and never restarted into.
        _ready.value = true;
        return;
      }

      switch (UpdatePolicy.decide(info)) {
        case UpdateAction.none:
          return;
        case UpdateAction.immediate:
          AirGridLogger.log(LogCategory.update, 'Starting immediate update');
          await _api.performImmediate();
        case UpdateAction.flexible:
          if (UpdatePolicy.isInDeclineCooldown(
            lastDeclinedAt: _lastDeclinedAt(),
            now: _clock(),
          )) {
            return;
          }
          AirGridLogger.log(LogCategory.update, 'Offering flexible update');
          if (await _api.startFlexible()) {
            _ready.value = true;
          } else {
            await _rememberDecline();
          }
      }
    } catch (error) {
      // Not installed from Play, offline, Play too old, or the user backed out.
      // None of these should ever reach the user.
      AirGridLogger.log(LogCategory.update, 'Update check skipped: $error');
    } finally {
      _checking = false;
    }
  }

  @override
  Future<void> installDownloadedUpdate() async {
    try {
      await _api.completeFlexible();
    } catch (error) {
      AirGridLogger.log(LogCategory.update, 'Update install failed: $error');
    }
  }

  DateTime? _lastDeclinedAt() {
    final millis = _prefs?.getInt(_declinedAtKey);
    return millis == null ? null : DateTime.fromMillisecondsSinceEpoch(millis);
  }

  Future<void> _rememberDecline() async {
    await _prefs?.setInt(_declinedAtKey, _clock().millisecondsSinceEpoch);
  }
}
