import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import 'package:solo_todo/src/data/local/app_database.dart';
import 'package:solo_todo/src/domain/category.dart';
import 'package:solo_todo/src/domain/todo.dart';

/// schemaVersion 11 → 12 (참고 사진 — todos.attachments).
///
/// 최신 스키마로 만든 DB 에서 attachments 컬럼을 떼고 user_version 을 11 로 되돌려
/// "v11 사용자 DB" 를 재현한 뒤 다시 연다 → onUpgrade(11, 12) 가 컬럼을 붙이고
/// 옛 row 는 사진 없음(빈 목록)으로 읽힌다.
void main() {
  test(
    'v11 DB → migrate → 옛 row 보존 + attachments 빈 목록, 이후 round-trip',
    () async {
      final raw = sqlite.sqlite3.openInMemory();
      addTearDown(raw.close);

      final fresh = AppDatabase(
        NativeDatabase.opened(raw, closeUnderlyingOnClose: false),
      );
      await fresh.customSelect('SELECT 1').get(); // onCreate 실행
      await fresh.close();

      raw.execute('ALTER TABLE todos DROP COLUMN attachments');
      raw.execute('''
      INSERT INTO todos (id, title, category, created_at, updated_at)
      VALUES ('old', '옛 할 일', 'work', '2026-12-01T00:00:00.000Z', '2026-12-01T00:00:00.000Z')
    ''');
      raw.execute('PRAGMA user_version = 11');

      final app = AppDatabase(
        NativeDatabase.opened(raw, closeUnderlyingOnClose: false),
      );
      addTearDown(app.close);

      final old = await app.todosDao.getById('old');
      expect(old!.title, '옛 할 일');
      expect(old.attachments, isEmpty);

      final now = DateTime.utc(2026, 12, 8);
      await app.todosDao.upsert(
        Todo(
          id: 'new',
          title: '사진 붙은 할 일',
          category: Category.work,
          createdAt: now,
          updatedAt: now,
          attachments: const ['a.jpg', 'b.jpg'],
        ),
      );
      expect((await app.todosDao.getById('new'))!.attachments, [
        'a.jpg',
        'b.jpg',
      ]);
      expect(
        raw.select('PRAGMA user_version').first['user_version'],
        greaterThanOrEqualTo(12),
      );
    },
  );
}
