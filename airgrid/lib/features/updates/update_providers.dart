import 'package:airgrid/domain/services/update_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Override in main.dart with `PlayUpdateService`.
///
/// Defaults to [NoUpdateService] so tests, non-Android platforms and a
/// forgotten override do nothing rather than crash.
final updateServiceProvider = Provider<UpdateService>(
  (ref) => NoUpdateService(),
);
