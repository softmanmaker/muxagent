import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

import '../../domain/session_config_snapshot.dart';
import '../../ui/chat/chat_state.dart';
import '../local/session_database.dart';
import 'session_chat_cache_dto.dart';

class SessionChatCacheRepository {
  final _cacheBySessionId = <String, SessionChatCacheEntry>{};
  final _changes = StreamController<String>.broadcast();

  Stream<String> get changes => _changes.stream;

  @visibleForTesting
  Map<String, SessionChatCacheEntry> get cacheBySessionId =>
      Map.unmodifiable(_cacheBySessionId);

  SessionChatCacheEntry? cacheForSession(String sessionId) {
    return _cacheBySessionId[sessionId];
  }

  SessionChatCacheEntry? renderableCacheForSession(String sessionId) {
    final entry = _cacheBySessionId[sessionId];
    if (entry == null || !entry.isRenderable) {
      return null;
    }
    return entry;
  }

  SessionChatCacheHydrated? hydratedCacheForSession(String sessionId) {
    final entry = renderableCacheForSession(sessionId);
    if (entry == null) {
      return null;
    }
    return hydrateSessionChatCacheEntry(entry);
  }

  Future<SessionChatCacheEntry?> reloadSession(String sessionId) async {
    SessionChatCacheEntry? entry;
    try {
      final db = await SessionDatabase.database;
      entry = await db.transaction<SessionChatCacheEntry?>((txn) async {
        const table = SessionDatabase.sessionChatCacheTable;
        final rows = await txn.rawQuery(
          'SELECT session_id, machine_id, cache_state, cache_version, '
          'last_applied_seq, updated_at FROM $table WHERE session_id = ?',
          [sessionId],
        );
        if (rows.isEmpty) return null;
        final result = Map<String, Object?>.of(rows.single);
        // Android CursorWindow cannot return an arbitrarily large row.
        // Slice bytes inside one snapshot and decode only after reassembly.
        const chunkSize = 256 * 1024;
        for (final field in [
          'title',
          'chat_state_json',
          'config_snapshot_json',
        ]) {
          final bytes = BytesBuilder(copy: false);
          while (true) {
            final part = await txn.rawQuery(
              'SELECT substr(CAST($field AS BLOB), ?, ?) AS data '
              'FROM $table WHERE session_id = ?',
              [bytes.length + 1, chunkSize, sessionId],
            );
            final data = part.single['data'] as Uint8List?;
            if (data == null) break;
            bytes.add(data);
            if (data.length < chunkSize) break;
          }
          result[field] = utf8.decode(bytes.takeBytes());
        }
        final json = result['chat_state_json'] as String;
        if (json.length >= chunkSize) {
          return compute(SessionChatCacheEntry.fromDatabaseRow, result);
        }
        return SessionChatCacheEntry.fromDatabaseRow(result);
      });
    } catch (error) {
      // A damaged local snapshot can be rebuilt from the paired machine.
      debugPrint('[ChatCache] Cannot read snapshot: ${error.runtimeType}');
    }
    if (entry == null) {
      _cacheBySessionId.remove(sessionId);
      return null;
    }
    _cacheBySessionId[sessionId] = entry;
    return entry;
  }

  Future<SessionChatCacheHydrated?> reloadHydratedSession(
    String sessionId,
  ) async {
    final entry = await reloadSession(sessionId);
    if (entry == null) {
      return null;
    }
    return hydrateSessionChatCacheEntry(entry);
  }

  Future<void> seedEmptyCache({
    required String sessionId,
    required String machineId,
    String title = '',
    SessionConfigSnapshot? configSnapshot,
  }) async {
    await persistSnapshot(
      sessionId: sessionId,
      machineId: machineId,
      title: title,
      chatState: ChatState(sessionId: sessionId),
      configSnapshot: configSnapshot ?? const SessionConfigSnapshot(),
      cacheState: SessionChatCacheState.empty,
      lastAppliedSeq: 0,
    );
  }

  Future<SessionChatCacheEntry> persistSnapshot({
    required String sessionId,
    required String machineId,
    required String title,
    required ChatState chatState,
    required SessionConfigSnapshot configSnapshot,
    required SessionChatCacheState cacheState,
    required int lastAppliedSeq,
    DateTime? updatedAt,
  }) async {
    final entry = buildSessionChatCacheEntry(
      sessionId: sessionId,
      machineId: machineId,
      title: title,
      chatState: chatState,
      configSnapshot: configSnapshot,
      cacheState: cacheState,
      lastAppliedSeq: lastAppliedSeq,
      updatedAt: updatedAt,
    );
    await upsert(entry);
    return entry;
  }

  Future<void> upsert(SessionChatCacheEntry entry) async {
    final db = await SessionDatabase.database;
    _invalidations.remove(entry.sessionId);
    // Reserve the write order before yielding to the encoder. Later
    // invalidations must not be overtaken by a slow ready snapshot.
    await db.transaction((txn) async {
      final row = entry.isNonEmpty
          ? await compute(_encodeSnapshot, entry)
          : entry.toDatabaseRow();
      await txn.insert(
        SessionDatabase.sessionChatCacheTable,
        row,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    });
    _cacheBySessionId[entry.sessionId] = entry;
    _changes.add(entry.sessionId);
  }

  static Map<String, Object?> _encodeSnapshot(SessionChatCacheEntry entry) =>
      entry.toDatabaseRow();

  void forgetMachine(String machineId) {
    for (final entry in _cacheBySessionId.values.toList()) {
      if (entry.machineId != machineId) continue;
      _cacheBySessionId.remove(entry.sessionId);
      _changes.add(entry.sessionId);
    }
  }

  Future<void> deleteSession(String sessionId) async {
    final db = await SessionDatabase.database;
    await db.delete(
      SessionDatabase.sessionChatCacheTable,
      where: 'session_id = ?',
      whereArgs: [sessionId],
    );
    if (_cacheBySessionId.remove(sessionId) != null) {
      _changes.add(sessionId);
    }
  }

  // Share one SQLite update across a burst of deltas. A new snapshot
  // starts a new generation even if the previous update is still pending.
  final _invalidations = <String, Future<bool>>{};

  Future<bool> markSessionCacheStale(String sessionId) {
    return _invalidations.putIfAbsent(sessionId, () {
      late final Future<bool> pending;
      pending = _markStale('session_id', sessionId)
          .then((count) => count > 0)
          .whenComplete(() {
            if (identical(_invalidations[sessionId], pending)) {
              _invalidations.remove(sessionId);
            }
          });
      return pending;
    });
  }

  Future<int> markMachineCachesStale(String machineId) =>
      _markStale('machine_id', machineId);

  // Invalidate unopened sessions too, without decoding or rewriting transcripts.
  Future<int> _markStale(String column, String id) async {
    final db = await SessionDatabase.database;
    final now = DateTime.now();
    final count = await db.update(
      SessionDatabase.sessionChatCacheTable,
      {'cache_state': 'stale', 'updated_at': now.toIso8601String()},
      where: '$column = ? AND cache_state = ?',
      whereArgs: [id, 'ready'],
    );
    for (final entry in _cacheBySessionId.values.toList()) {
      if ((column == 'session_id' ? entry.sessionId : entry.machineId) != id ||
          entry.cacheState != SessionChatCacheState.ready) {
        continue;
      }
      _cacheBySessionId[entry.sessionId] = entry.copyWith(
        cacheState: SessionChatCacheState.stale,
        updatedAt: now,
      );
      _changes.add(entry.sessionId);
    }
    return count;
  }

  void dispose() {
    _changes.close();
  }
}
