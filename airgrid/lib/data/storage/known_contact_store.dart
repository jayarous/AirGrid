import 'dart:async';
import 'dart:convert';

import 'package:airgrid/domain/models/known_contact.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Persists and exposes the set of mesh peers whose identities are known.
///
/// Two implementations are provided:
/// - [SharedPrefsKnownContactStore] — production, backed by SharedPreferences.
/// - [InMemoryKnownContactStore] — ephemeral, used in tests and as the default
///   when no persistent store is injected.
abstract class KnownContactStore {
  /// Stream that emits the full contact list whenever it changes.
  Stream<List<KnownContact>> get contactsStream;

  /// Current snapshot of all known contacts.
  List<KnownContact> get contacts;

  /// Insert or update a contact.
  ///
  /// The in-memory state is always updated synchronously (no internal
  /// awaits) so callers may safely fire-and-forget via [unawaited].
  Future<void> upsert(KnownContact contact);

  /// Clears [lastEndpointId] for [nodeId] when a direct peer disconnects.
  Future<void> markOffline(String nodeId);

  /// Marks the contact identified by [nodeId] as blocked.
  ///
  /// Blocking is local-only and never communicated to the peer.
  /// Silently ignores an unknown or already-blocked [nodeId].
  Future<void> block(String nodeId);

  /// Removes the block for the contact identified by [nodeId].
  ///
  /// Silently ignores an unknown or already-unblocked [nodeId].
  Future<void> unblock(String nodeId);

  /// Returns true if the contact identified by [nodeId] is currently blocked.
  bool isBlocked(String nodeId);

  /// All contacts that are currently blocked.
  List<KnownContact> get blockedContacts;

  /// Marks the contact identified by [nodeId] as trusted.
  ///
  /// Trust is local-only and never communicated to the peer.
  /// Silently ignores an unknown or already-trusted [nodeId].
  Future<void> trust(String nodeId);

  /// Removes trust for the contact identified by [nodeId].
  ///
  /// Silently ignores an unknown or already-untrusted [nodeId].
  Future<void> untrust(String nodeId);

  /// Sets whether private walkie should auto-start for the contact.
  Future<void> setWalkieAlwaysOn(String nodeId, bool enabled);

  /// Returns true if private walkie auto-start is enabled for [nodeId].
  bool isWalkieAlwaysOn(String nodeId);

  /// Marks the private chat with [nodeId] as closed (hidden by default).
  Future<void> closeChat(String nodeId);

  /// Reopens a previously closed private chat with [nodeId].
  Future<void> reopenChat(String nodeId);

  /// Returns true if the private chat with [nodeId] is currently closed.
  bool isChatClosed(String nodeId);

  /// All contacts whose private chats are currently closed.
  List<KnownContact> get closedContacts;

  /// Returns true if the contact identified by [nodeId] is currently trusted.
  bool isTrusted(String nodeId);

  /// All contacts that are currently trusted.
  List<KnownContact> get trustedContacts;

  /// Releases resources. Called from [AirGridMeshService.dispose].
  Future<void> dispose();
}

// ---------------------------------------------------------------------------

/// Upper bound on remembered contacts. A key_announce with a fresh node id
/// creates a record, so without a cap a spamming peer grows the persisted blob
/// (and every rewrite of it) without limit.
const int kMaxKnownContacts = 2000;

/// Merges an announced [incoming] contact over what is already stored.
///
/// Local-only flags always survive an ordinary re-announce. They do not all
/// survive a *key change*: [walkieAlwaysOn] auto-starts a live voice session,
/// and it was granted to the previous key, so it is cleared when the same node
/// id shows up with a different public key. (Trust and block are deliberately
/// kept: key changes are already surfaced to the user by the mesh layer.)
KnownContact _mergeUpsert(KnownContact? existing, KnownContact incoming) {
  if (existing == null) return incoming;
  final keyChanged =
      existing.publicKeyBase64.isNotEmpty &&
      existing.publicKeyBase64 != incoming.publicKeyBase64;
  return incoming.copyWith(
    lastEndpointId: incoming.lastEndpointId ?? existing.lastEndpointId,
    isBlocked: existing.isBlocked,
    isTrusted: existing.isTrusted,
    walkieAlwaysOn: keyChanged ? false : existing.walkieAlwaysOn,
    isChatClosed: existing.isChatClosed,
  );
}

/// Drops the least-recently-seen contacts once [contacts] exceeds
/// [kMaxKnownContacts]. Contacts the user acted on (blocked, trusted, chat
/// closed, walkie always-on) and [keep] are never evicted.
void _evictOverflow(Map<String, KnownContact> contacts, {String? keep}) {
  final overflow = contacts.length - kMaxKnownContacts;
  if (overflow <= 0) return;
  final candidates =
      contacts.values
          .where(
            (c) =>
                c.nodeId != keep &&
                !c.isBlocked &&
                !c.isTrusted &&
                !c.isChatClosed &&
                !c.walkieAlwaysOn,
          )
          .toList()
        ..sort((a, b) => a.lastSeenAt.compareTo(b.lastSeenAt));
  for (final c in candidates.take(overflow)) {
    contacts.remove(c.nodeId);
  }
}

/// [SharedPreferences]-backed [KnownContactStore].
///
/// The in-memory map is always mutated synchronously; SharedPreferences writes
/// happen as best-effort background fire-and-forget.
class SharedPrefsKnownContactStore implements KnownContactStore {
  static const _prefsKey = 'airgrid_known_contacts';

  final SharedPreferences _prefs;
  final _contacts = <String, KnownContact>{};
  final _controller = StreamController<List<KnownContact>>.broadcast();

  SharedPrefsKnownContactStore._(this._prefs) {
    _loadFromPrefs();
  }

  static Future<SharedPrefsKnownContactStore> create() async {
    final prefs = await SharedPreferences.getInstance();
    return SharedPrefsKnownContactStore._(prefs);
  }

  /// Where a blob that could not be fully read is kept. The next [_persist]
  /// overwrites [_prefsKey], so without this copy one bad record would turn
  /// into the permanent loss of every contact.
  static const _quarantineKey = 'airgrid_known_contacts_corrupt';

  void _loadFromPrefs() {
    final raw = _prefs.getString(_prefsKey);
    if (raw == null) return;
    var damaged = false;
    try {
      final list = jsonDecode(raw) as List<dynamic>;
      for (final item in list) {
        // Parse record by record so one bad entry costs one contact, not all.
        try {
          final c = KnownContact.fromJson(item as Map<String, dynamic>);
          _contacts[c.nodeId] = c;
        } catch (_) {
          damaged = true;
        }
      }
    } catch (_) {
      damaged = true;
    }
    if (damaged && _prefs.getString(_quarantineKey) == null) {
      unawaited(_persistSafely(() => _prefs.setString(_quarantineKey, raw)));
    }
    if (_contacts.isNotEmpty) _emit();
  }

  Future<void> _persist() async {
    final json = jsonEncode(_contacts.values.map((c) => c.toJson()).toList());
    await _prefs.setString(_prefsKey, json);
  }

  /// Fire-and-forget persistence that never surfaces as an unhandled error.
  /// The in-memory map stays authoritative for this session.
  void _persistInBackground() {
    unawaited(_persistSafely(_persist));
  }

  Future<void> _persistSafely(Future<Object?> Function() write) async {
    try {
      await write();
    } catch (_) {
      // Best effort: a failed write must not crash the caller.
    }
  }

  void _emit() {
    if (_controller.isClosed) return;
    _controller.add(List.unmodifiable(_contacts.values.toList()));
  }

  @override
  Stream<List<KnownContact>> get contactsStream => _controller.stream;

  @override
  List<KnownContact> get contacts =>
      List.unmodifiable(_contacts.values.toList());

  @override
  Future<void> upsert(KnownContact contact) async {
    final existing = _contacts[contact.nodeId];
    _contacts[contact.nodeId] = _mergeUpsert(existing, contact);
    _evictOverflow(_contacts, keep: contact.nodeId);
    _emit();
    _persistInBackground();
  }

  @override
  Future<void> markOffline(String nodeId) async {
    final c = _contacts[nodeId];
    if (c == null || c.lastEndpointId == null) return;
    _contacts[nodeId] = c.copyWith(clearEndpointId: true);
    _emit();
    _persistInBackground();
  }

  @override
  Future<void> block(String nodeId) async {
    final c = _contacts[nodeId];
    if (c == null || c.isBlocked) return;
    _contacts[nodeId] = c.copyWith(isBlocked: true);
    _emit();
    _persistInBackground();
  }

  @override
  Future<void> unblock(String nodeId) async {
    final c = _contacts[nodeId];
    if (c == null || !c.isBlocked) return;
    _contacts[nodeId] = c.copyWith(isBlocked: false);
    _emit();
    _persistInBackground();
  }

  @override
  bool isBlocked(String nodeId) => _contacts[nodeId]?.isBlocked ?? false;

  @override
  List<KnownContact> get blockedContacts =>
      List.unmodifiable(_contacts.values.where((c) => c.isBlocked).toList());

  @override
  Future<void> trust(String nodeId) async {
    final c = _contacts[nodeId];
    if (c == null || c.isTrusted) return;
    _contacts[nodeId] = c.copyWith(isTrusted: true);
    _emit();
    _persistInBackground();
  }

  @override
  Future<void> untrust(String nodeId) async {
    final c = _contacts[nodeId];
    if (c == null || !c.isTrusted) return;
    _contacts[nodeId] = c.copyWith(isTrusted: false, walkieAlwaysOn: false);
    _emit();
    _persistInBackground();
  }

  @override
  Future<void> setWalkieAlwaysOn(String nodeId, bool enabled) async {
    final c = _contacts[nodeId];
    if (c == null || c.walkieAlwaysOn == enabled) return;
    _contacts[nodeId] = c.copyWith(walkieAlwaysOn: enabled);
    _emit();
    _persistInBackground();
  }

  @override
  bool isTrusted(String nodeId) => _contacts[nodeId]?.isTrusted ?? false;

  @override
  bool isWalkieAlwaysOn(String nodeId) =>
      _contacts[nodeId]?.walkieAlwaysOn ?? false;

  @override
  Future<void> closeChat(String nodeId) async {
    final c = _contacts[nodeId];
    if (c == null || c.isChatClosed) return;
    _contacts[nodeId] = c.copyWith(isChatClosed: true);
    _emit();
    _persistInBackground();
  }

  @override
  Future<void> reopenChat(String nodeId) async {
    final c = _contacts[nodeId];
    if (c == null || !c.isChatClosed) return;
    _contacts[nodeId] = c.copyWith(isChatClosed: false);
    _emit();
    _persistInBackground();
  }

  @override
  bool isChatClosed(String nodeId) => _contacts[nodeId]?.isChatClosed ?? false;

  @override
  List<KnownContact> get closedContacts =>
      List.unmodifiable(_contacts.values.where((c) => c.isChatClosed).toList());

  @override
  List<KnownContact> get trustedContacts =>
      List.unmodifiable(_contacts.values.where((c) => c.isTrusted).toList());

  @override
  Future<void> dispose() async => _controller.close();
}

// ---------------------------------------------------------------------------

/// In-memory [KnownContactStore] — no persistence.
///
/// Used as the default implementation inside [AirGridMeshService] when no
/// external store is provided (i.e. unit tests and lightweight scenarios).
class InMemoryKnownContactStore implements KnownContactStore {
  final _contacts = <String, KnownContact>{};
  final _controller = StreamController<List<KnownContact>>.broadcast();

  void _emit() {
    if (_controller.isClosed) return;
    _controller.add(List.unmodifiable(_contacts.values.toList()));
  }

  @override
  Stream<List<KnownContact>> get contactsStream => _controller.stream;

  @override
  List<KnownContact> get contacts =>
      List.unmodifiable(_contacts.values.toList());

  @override
  Future<void> upsert(KnownContact contact) async {
    final existing = _contacts[contact.nodeId];
    _contacts[contact.nodeId] = _mergeUpsert(existing, contact);
    _evictOverflow(_contacts, keep: contact.nodeId);
    _emit();
  }

  @override
  Future<void> markOffline(String nodeId) async {
    final c = _contacts[nodeId];
    if (c == null || c.lastEndpointId == null) return;
    _contacts[nodeId] = c.copyWith(clearEndpointId: true);
    _emit();
  }

  @override
  Future<void> block(String nodeId) async {
    final c = _contacts[nodeId];
    if (c == null || c.isBlocked) return;
    _contacts[nodeId] = c.copyWith(isBlocked: true);
    _emit();
  }

  @override
  Future<void> unblock(String nodeId) async {
    final c = _contacts[nodeId];
    if (c == null || !c.isBlocked) return;
    _contacts[nodeId] = c.copyWith(isBlocked: false);
    _emit();
  }

  @override
  bool isBlocked(String nodeId) => _contacts[nodeId]?.isBlocked ?? false;

  @override
  List<KnownContact> get blockedContacts =>
      List.unmodifiable(_contacts.values.where((c) => c.isBlocked).toList());

  @override
  Future<void> trust(String nodeId) async {
    final c = _contacts[nodeId];
    if (c == null || c.isTrusted) return;
    _contacts[nodeId] = c.copyWith(isTrusted: true);
    _emit();
  }

  @override
  Future<void> untrust(String nodeId) async {
    final c = _contacts[nodeId];
    if (c == null || !c.isTrusted) return;
    _contacts[nodeId] = c.copyWith(isTrusted: false, walkieAlwaysOn: false);
    _emit();
  }

  @override
  Future<void> setWalkieAlwaysOn(String nodeId, bool enabled) async {
    final c = _contacts[nodeId];
    if (c == null || c.walkieAlwaysOn == enabled) return;
    _contacts[nodeId] = c.copyWith(walkieAlwaysOn: enabled);
    _emit();
  }

  @override
  Future<void> closeChat(String nodeId) async {
    final c = _contacts[nodeId];
    if (c == null || c.isChatClosed) return;
    _contacts[nodeId] = c.copyWith(isChatClosed: true);
    _emit();
  }

  @override
  Future<void> reopenChat(String nodeId) async {
    final c = _contacts[nodeId];
    if (c == null || !c.isChatClosed) return;
    _contacts[nodeId] = c.copyWith(isChatClosed: false);
    _emit();
  }

  @override
  bool isChatClosed(String nodeId) => _contacts[nodeId]?.isChatClosed ?? false;

  @override
  List<KnownContact> get closedContacts =>
      List.unmodifiable(_contacts.values.where((c) => c.isChatClosed).toList());

  @override
  bool isTrusted(String nodeId) => _contacts[nodeId]?.isTrusted ?? false;

  @override
  bool isWalkieAlwaysOn(String nodeId) =>
      _contacts[nodeId]?.walkieAlwaysOn ?? false;

  @override
  List<KnownContact> get trustedContacts =>
      List.unmodifiable(_contacts.values.where((c) => c.isTrusted).toList());

  @override
  Future<void> dispose() async => _controller.close();
}
