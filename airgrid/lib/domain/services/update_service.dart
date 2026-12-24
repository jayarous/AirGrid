import 'package:flutter/foundation.dart';

/// What the store says about a newer version of the app.
///
/// A plain value so the decision in [UpdatePolicy] is testable with no Play
/// dependency, mirroring how `BillingService` keeps Play out of the domain.
@immutable
class UpdateAvailability {
  const UpdateAvailability({
    required this.isAvailable,
    this.flexibleAllowed = false,
    this.immediateAllowed = false,
    this.stalenessDays,
    this.priority = 0,
    this.alreadyDownloaded = false,
    this.isDownloading = false,
  });

  /// No newer version, or the store could not say.
  static const UpdateAvailability none = UpdateAvailability(isAvailable: false);

  /// A newer version is live for this device.
  final bool isAvailable;

  /// The store permits a background (flexible) update right now.
  final bool flexibleAllowed;

  /// The store permits a blocking (immediate) update right now.
  final bool immediateAllowed;

  /// Days since the store first learned of this update, when it knows.
  final int? stalenessDays;

  /// Developer-set priority, 0 (default) to 5.
  final int priority;

  /// A flexible update was already downloaded and only awaits a restart.
  final bool alreadyDownloaded;

  /// The store is downloading or installing an update right now.
  final bool isDownloading;
}

/// What came of the user asking for updates.
enum UpdateCheckResult {
  /// This is the newest version the store has for this device.
  upToDate,

  /// The store is now showing its own update prompt.
  offered,

  /// An update is already on its way.
  downloading,

  /// An update is downloaded and only needs a restart.
  ready,

  /// An update exists but has to be installed from the store's own page.
  storeOnly,

  /// The store could not be asked: offline, or not installed from Play.
  unavailable,
}

/// How hard to push an available update.
enum UpdateAction {
  /// Do nothing.
  none,

  /// Offer it, and download in the background while the app keeps running.
  flexible,

  /// Block the app until it is installed. Reserved for updates that matter.
  immediate,
}

/// Decides how to present an update. Pure, so every rule is unit-tested.
class UpdatePolicy {
  UpdatePolicy._();

  /// An update this old stops being optional.
  static const int mandatoryAfterDays = 14;

  /// A developer-set priority at or above this is treated as critical.
  static const int mandatoryPriority = 4;

  /// How long to leave the user alone after they decline a flexible update.
  static const Duration declineCooldown = Duration(days: 3);

  static UpdateAction decide(UpdateAvailability info) {
    if (!info.isAvailable) return UpdateAction.none;

    final mandatory =
        info.priority >= mandatoryPriority ||
        (info.stalenessDays ?? 0) >= mandatoryAfterDays;
    if (mandatory && info.immediateAllowed) return UpdateAction.immediate;
    if (info.flexibleAllowed) return UpdateAction.flexible;
    // A mandatory update that can only be flexible is still better offered
    // than dropped; one that is neither allowed cannot be shown at all.
    return UpdateAction.none;
  }

  /// Whether a flexible prompt should be suppressed because the user declined
  /// one recently. Immediate prompts are never suppressed.
  static bool isInDeclineCooldown({
    required DateTime? lastDeclinedAt,
    required DateTime now,
  }) {
    if (lastDeclinedAt == null) return false;
    final elapsed = now.difference(lastDeclinedAt);
    // A negative elapsed time means the clock moved back; do not stay silent
    // indefinitely because of it.
    return !elapsed.isNegative && elapsed < declineCooldown;
  }
}

/// Tells the user a newer version exists and helps them install it.
abstract class UpdateService {
  /// True once an update has been downloaded and only needs a restart.
  ValueListenable<bool> get updateReady;

  /// Checks the store and, when warranted, prompts. Never throws: an
  /// unreachable store or a build not installed from Play is simply "no
  /// update". Safe to call more than once; overlapping calls are ignored.
  Future<void> checkForUpdate();

  /// As [checkForUpdate], but does nothing when the store was asked recently.
  /// For the app coming back to the screen: with the mesh keeping it alive, a
  /// fresh start can be weeks apart.
  Future<void> checkIfDue();

  /// Checks because the user asked, so a recent "not now" does not count.
  /// Never throws. Returns once the outcome is known, without waiting for a
  /// download to finish.
  Future<UpdateCheckResult> checkNow();

  /// Installs the downloaded update, restarting the app.
  Future<void> installDownloadedUpdate();
}

/// Used where updates do not apply: tests, non-Android platforms, and any
/// provider scope that forgot its override.
class NoUpdateService implements UpdateService {
  NoUpdateService();

  final ValueNotifier<bool> _ready = ValueNotifier<bool>(false);

  @override
  ValueListenable<bool> get updateReady => _ready;

  @override
  Future<void> checkForUpdate() async {}

  @override
  Future<void> checkIfDue() async {}

  @override
  Future<UpdateCheckResult> checkNow() async => UpdateCheckResult.unavailable;

  @override
  Future<void> installDownloadedUpdate() async {}
}
