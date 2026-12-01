import 'dart:async';
import 'dart:io';
import 'package:calenfi/data/local/db/database.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' show SqliteException;

void main() {
  test('a busy error from the action never replays the action', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    var calls = 0;
    await expectLater(db.writeTransaction<void>(() async {
      calls++;
      throw SqliteException(5, 'busy');
    }), throwsA(isA<SqliteException>()));
    expect(calls, 1);
  });
  test('second engine reads the committed state before modifying it', () async {
    final dir = await Directory.systemTemp.createTemp('calendar-contention');
    final file = File('${dir.path}/calendar.sqlite');
    AppDatabase connect() => AppDatabase(NativeDatabase.createInBackground(file,
      setup: (db) => db.execute('PRAGMA busy_timeout=5000; PRAGMA journal_mode=WAL;')));
    final ui = connect(), worker = connect();
    try {
      await ui.customStatement('CREATE TABLE counter (n INTEGER)');
      await ui.customStatement('INSERT INTO counter VALUES (0)');
      await worker.customSelect('SELECT * FROM counter').get();
      final locked = Completer<void>(), release = Completer<void>();
      Future<void> increment(AppDatabase db, {bool hold = false}) =>
        db.writeTransaction(() async {
          final n = (await db.customSelect('SELECT n FROM counter').getSingle()).read<int>('n');
          if (hold) { locked.complete(); await release.future; }
          await db.customStatement('UPDATE counter SET n=?',[n+1]);
        });
      final first = increment(worker, hold:true);
      await locked.future;
      final second = increment(ui);
      await Future<void>.delayed(const Duration(milliseconds:100));
      release.complete();
      await Future.wait([first,second]);
      expect((await ui.customSelect('SELECT n FROM counter').getSingle()).read<int>('n'),2);
    } finally {
      await worker.close(); await ui.close(); await dir.delete(recursive:true);
    }
  });
}
