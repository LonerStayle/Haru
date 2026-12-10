import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:solo_todo/src/data/attachments/attachment_store.dart';
import 'package:solo_todo/src/domain/category.dart';
import 'package:solo_todo/src/domain/group.dart';
import 'package:solo_todo/src/domain/todo.dart';
import 'package:solo_todo/src/features/add_todo/add_todo_sheet.dart';
import 'package:solo_todo/src/features/attachments/attachment_providers.dart';
import 'package:solo_todo/src/features/category/categories_controller.dart';
import 'package:solo_todo/src/features/category/groups_controller.dart';

/// 파일 IO 없이 삭제 요청만 기록하는 저장소.
class _RecordingStore extends AttachmentStore {
  _RecordingStore() : super(rootDir: () async => Directory.systemTemp);

  final removed = <String>[];

  @override
  Future<void> remove(Iterable<String> keys) async => removed.addAll(keys);
}

/// 편집 시트의 참고 사진 — 닫힘=저장 모델 안에서 사진 목록이 함께 저장되고,
/// 뺀 사진 파일은 저장 뒤에 정리된다.
void main() {
  late _RecordingStore store;

  Future<List<Todo>> mount(WidgetTester tester, Todo initial) async {
    await tester.binding.setSurfaceSize(const Size(700, 1400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    store = _RecordingStore();
    final updates = <Todo>[];
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          categoriesProvider.overrideWith(
            (_) => Stream.value(Category.builtinSeeds),
          ),
          groupsProvider.overrideWith((_) => Stream.value(<Group>[])),
          attachmentStoreProvider.overrideWithValue(store),
          attachmentFileProvider.overrideWith((ref, key) async => null),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => Center(
                child: ElevatedButton(
                  key: const ValueKey('open-sheet'),
                  onPressed: () => AddTodoSheet.show(
                    context,
                    initialCategory: Category.daily,
                    initialTodo: initial,
                    onSubmit: (_) {},
                    onUpdate: updates.add,
                  ),
                  child: const Text('열기'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('open-sheet')));
    await tester.pumpAndSettle();
    return updates;
  }

  Todo withPhotos(List<String> keys) => Todo(
    id: 'p-1',
    title: '사진 있는 할 일',
    category: Category.work,
    createdAt: DateTime.utc(2026, 12, 1),
    updatedAt: DateTime.utc(2026, 12, 1),
    attachments: keys,
  );

  Future<void> tapBarrier(WidgetTester tester) async {
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
  }

  testWidgets('사진이 있으면 더보기가 펼쳐진 채 썸네일이 보인다', (tester) async {
    await mount(tester, withPhotos(['a.jpg', 'b.jpg']));
    expect(
      find.byKey(const ValueKey('attachment-thumb-a.jpg')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('attachment-thumb-b.jpg')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('attachment-add')), findsOneWidget);
  });

  testWidgets('사진을 빼고 닫으면 빠진 목록으로 저장되고, 그 뒤에 파일이 정리된다', (tester) async {
    final updates = await mount(tester, withPhotos(['a.jpg', 'b.jpg']));
    await tester.tap(find.byKey(const ValueKey('attachment-remove-a.jpg')));
    await tester.pump();
    expect(store.removed, isEmpty, reason: '원래 있던 사진은 저장 전에 지우지 않는다');

    await tapBarrier(tester);
    expect(updates.single.attachments, ['b.jpg']);
    expect(store.removed, ['a.jpg']);
  });

  testWidgets('사진을 건드리지 않고 닫으면 목록이 그대로이고 아무 파일도 지우지 않는다', (tester) async {
    final updates = await mount(tester, withPhotos(['a.jpg']));
    await tapBarrier(tester);
    expect(updates.single.attachments, ['a.jpg']);
    expect(store.removed, isEmpty);
  });
}
