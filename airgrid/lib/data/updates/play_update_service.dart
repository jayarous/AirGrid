import 'dart:async';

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
      isDownloading: switch (info.installStatus) {
        iau.InstallStatus.pending ||
        iau.InstallStatus.downloading ||
        iau.InstallStatus.installing => true,
        _ => false,
      },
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
/// It asks Play whether a newer version is live on launch, when the app returns
/// to the screen, and when the user asks. While the app is closed, the native
/// `UpdateCheckJobService` does the asking and posts a notification instead.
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

  /// How long [checkIfDue] waits after asking Play, and after failing to.
  static const checkInterval = Duration(hours: 12);
  static const retryInterval = Duration(hours: 1);

  final PlayUpdateApi _api;
  final SharedPreferences? _prefs;
  final DateTime Function() _clock;
  final ValueNotifier<bool> _ready = ValueNotifier<bool>(false);

  /// The question to Play in progress, shared by overlapping callers.
  Future<UpdateAvailability?>? _query;
  DateTime? _nextCheckAt;

  @override
  ValueListenable<bool> get updateReady => _ready;

  @override
  Future<void> checkForUpdate() async {
    if (_query != null) return;
    final info = await _askPlay();
    if (info == null || info.isDownloading || info.alreadyDownloaded) return;

    final action = UpdatePolicy.decide(info);
    if (action == UpdateAction.flexible &&
        UpdatePolicy.isInDeclineCooldown(
          lastDeclinedAt: _lastDeclinedAt(),
          now: _clock(),
        )) {
      return;
    }
    await _offer(action);
  }

  @override
  Future<void> checkIfDue() async {
    final next = _nextCheckAt;
    // The launch check comes first. A cold start can also report itself as a
    // resume, and answering both would prompt twice.
    if (next == null) return;
    final wait = next.difference(_clock());
    // A wait longer than the interval means the clock was set back.
    if (!wait.isNegative && wait <= checkInterval) return;
    await checkForUpdate();
  }

  @override
  Future<UpdateCheckResult> checkNow() async {
    final info = await _askPlay();
    if (info == null) return UpdateCheckResult.unavailable;
    if (info.alreadyDownloaded) return UpdateCheckResult.ready;
    if (info.isDownloading) return UpdateCheckResult.downloading;
    if (!info.isAvailable) return UpdateCheckResult.upToDate;

    final action = UpdatePolicy.decide(info);
    if (action == UpdateAction.none) return UpdateCheckResult.storeOnly;
    // Not awaited: a flexible offer only completes once it has downloaded.
    unawaited(_offer(action));
    return UpdateCheckResult.offered;
  }

  /// Asks Play what is available. Null when it cannot say.
  Future<UpdateAvailability?> _askPlay() =>
      _query ??= _runQuery().whenComplete(() => _query = null);

  Future<UpdateAvailability?> _runQuery() async {
    _nextCheckAt = _clock().add(checkInterval);
    try {
      final info = await _api.check();
      // Possibly downloaded on an earlier run and never restarted into.
      if (info.alreadyDownloaded) _ready.value = true;
      return info;
    } catch (error) {
      // Not installed from Play, offline, or Play too old.
      AirGridLogger.log(LogCategory.update, 'Update check skipped: $error');
      _nextCheckAt = _clock().add(retryInterval);
      return null;
    }
  }

  Future<void> _offer(UpdateAction action) async {
    try {
      switch (action) {
        case UpdateAction.none:
          return;
        case UpdateAction.immediate:
          AirGridLogger.log(LogCategory.update, 'Starting immediate update');
          await _api.performImmediate();
        case UpdateAction.flexible:
          AirGridLogger.log(LogCategory.update, 'Offering flexible update');
          if (await _api.startFlexible()) {
            _ready.value = true;
          } else {
            await _rememberDecline();
          }
      }
    } catch (error) {
      AirGridLogger.log(LogCategory.update, 'Update not installed: $error');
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
