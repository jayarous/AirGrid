/// Applies a setting in memory at once, then persists it, undoing the in-memory
/// change if the write fails.
///
/// The stores expose synchronous `current*` getters that callers read right
/// after setting, so memory is updated first. But a failed write used to leave
/// memory and disk disagreeing: the setting looked applied for the session and
/// silently reverted on the next launch. Rolling back keeps the two in step and
/// lets the caller see that the save did not happen.
///
/// `SharedPreferences` reports some failures as a `false` result rather than an
/// exception; both are treated as failure.
Future<void> applyThenPersist({
  required void Function() apply,
  required void Function() rollback,
  required Future<bool> Function() persist,
}) async {
  apply();
  try {
    if (!await persist()) {
      throw StateError('SharedPreferences write failed');
    }
  } catch (_) {
    rollback();
    rethrow;
  }
}
