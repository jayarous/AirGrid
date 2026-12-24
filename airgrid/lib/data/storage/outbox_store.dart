import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:airgrid/core/logger.dart';
import 'package:path/path.dart' as p;

/// One of this user's own private messages, waiting for its recipient.
class StoredOutboxEntry {
  const StoredOutboxEntry({
    required this.packetId,
    required this.statusMessageId,
    required this.queuedAt,
    required this.packetBytes,
    this.recipientKeyBase64,
  });

  /// Id of the packet on the wire. Unique per entry.
  final String packetId;

  /// Id of the chat bubble that shows this message's delivery status. Differs
  /// from [packetId] when a photo is re-sent under a fresh packet id.
  final String statusMessageId;

  final DateTime queuedAt;

  /// The encoded packet. Its content is already encrypted for the recipient,
  /// so nothing readable is written here.
  final Uint8List packetBytes;

  /// The recipient key the content was encrypted with.
  final String? recipientKeyBase64;
}

/// Keeps waiting messages across an app restart.
abstract interface class OutboxStore {
  Future<void> save(StoredOutboxEntry entry);
  Future<void> remove(String packetId);
  Future<List<StoredOutboxEntry>> loadAll();
}

class InMemoryOutboxStore implements OutboxStore {
  final entries = <String, StoredOutboxEntry>{};

  @override
  Future<void> save(StoredOutboxEntry entry) async =>
      entries[entry.packetId] = entry;

  @override
  Future<void> remove(String packetId) async => entries.remove(packetId);

  @override
  Future<List<StoredOutboxEntry>> loadAll() async => entries.values.toList();
}

/// Stores each entry as one file.
///
/// Files rather than the message database because an encoded file attachment
/// can reach several megabytes, and Android cannot read a SQLite row much over
/// 2 MB back out.
///
/// File layout: 4-byte big-endian header length, JSON header, packet bytes.
class FileOutboxStore implements OutboxStore {
  FileOutboxStore(this._directory);

  static const _extension = '.msg';
  static final _unsafeChars = RegExp(r'[^A-Za-z0-9_-]');

  /// Resolved on first use, so opening the store never delays app start.
  final Future<Directory> Function() _directory;

  /// Tail of the operation queue. A message can be delivered while its save is
  /// still being written; running strictly in order stops the late save from
  /// bringing a removed entry back.
  Future<void> _tail = Future<void>.value();

  Future<T> _serialized<T>(Future<T> Function() operation) {
    final result = _tail.then((_) => operation());
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<File> _fileFor(String packetId) async {
    final dir = await _directory();
    final name = packetId.replaceAll(_unsafeChars, '_');
    return File(p.join(dir.path, '$name$_extension'));
  }

  @override
  Future<void> save(StoredOutboxEntry entry) => _serialized(() async {
    final file = await _fileFor(entry.packetId);
    await file.parent.create(recursive: true);
    final header = utf8.encode(
      jsonEncode({
        'packetId': entry.packetId,
        'statusMessageId': entry.statusMessageId,
        'queuedAt': entry.queuedAt.millisecondsSinceEpoch,
        'recipientKey': entry.recipientKeyBase64,
      }),
    );
    final length = ByteData(4)..setUint32(0, header.length);
    final bytes = BytesBuilder(copy: false)
      ..add(length.buffer.asUint8List())
      ..add(header)
      ..add(entry.packetBytes);
    // Write aside, then rename: a crash mid-write must not leave half an entry
    // under the real name.
    final temp = File('${file.path}.tmp');
    await temp.writeAsBytes(bytes.takeBytes(), flush: true);
    await temp.rename(file.path);
  });

  @override
  Future<void> remove(String packetId) => _serialized(() async {
    final file = await _fileFor(packetId);
    if (await file.exists()) await file.delete();
  });

  @override
  Future<List<StoredOutboxEntry>> loadAll() => _serialized(() async {
    final dir = await _directory();
    if (!await dir.exists()) return const <StoredOutboxEntry>[];
    final entries = <StoredOutboxEntry>[];
    await for (final file in dir.list()) {
      if (file is! File) continue;
      final entry = file.path.endsWith(_extension) ? await _read(file) : null;
      if (entry != null) {
        entries.add(entry);
        continue;
      }
      // A leftover temp file or a damaged entry can never be delivered.
      try {
        await file.delete();
      } on FileSystemException {
        // Best effort; it is skipped again on the next load.
      }
    }
    entries.sort((a, b) => a.queuedAt.compareTo(b.queuedAt));
    return entries;
  });

  Future<StoredOutboxEntry?> _read(File file) async {
    try {
      final bytes = await file.readAsBytes();
      final headerLength = ByteData.sublistView(bytes, 0, 4).getUint32(0);
      final headerEnd = 4 + headerLength;
      final header =
          jsonDecode(utf8.decode(Uint8List.sublistView(bytes, 4, headerEnd)))
              as Map<String, dynamic>;
      return StoredOutboxEntry(
        packetId: header['packetId'] as String,
        statusMessageId: header['statusMessageId'] as String,
        queuedAt: DateTime.fromMillisecondsSinceEpoch(
          header['queuedAt'] as int,
        ),
        recipientKeyBase64: header['recipientKey'] as String?,
        packetBytes: Uint8List.sublistView(bytes, headerEnd),
      );
    } catch (e) {
      AirGridLogger.log(
        LogCategory.storage,
        'Discarding unreadable waiting message: $e',
      );
      return null;
    }
  }
}
