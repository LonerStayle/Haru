import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import 'package:solo_todo/src/data/attachments/attachment_store.dart';

/// 참고 사진 저장소 — 축소·변환 규칙과 오프라인 대기열(업로드/원격 삭제) 검증.
/// Supabase 클라이언트 없이(=로그아웃·로컬 모드) 동작하는 경로만 다룬다.
void main() {
  late Directory root;
  late AttachmentStore store;
  var seq = 0;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('haru_attach_');
    seq = 0;
    store = AttachmentStore(
      rootDir: () async => root,
      idGen: () => 'id${seq++}',
    );
  });

  tearDown(() async {
    if (root.existsSync()) await root.delete(recursive: true);
  });

  Uint8List png(int w, int h, {bool transparent = false}) {
    final image = img.Image(
      width: w,
      height: h,
      numChannels: transparent ? 4 : 3,
    );
    img.fill(
      image,
      color: transparent
          ? img.ColorRgba8(0, 0, 0, 0)
          : img.ColorRgb8(200, 100, 50),
    );
    return img.encodePng(image);
  }

  File inDir(String dir, String name) => File(p.join(root.path, dir, name));

  group('normalizeImage', () {
    test('긴 변이 maxSide 를 넘으면 비율 유지로 줄이고 JPEG 로 바꾼다', () {
      final out = img.decodeJpg(normalizeImage(png(4096, 1024)))!;
      expect(out.width, AttachmentStore.maxSide);
      expect(out.height, 400);
    });

    test('작은 이미지는 크기를 그대로 둔다', () {
      final out = img.decodeJpg(normalizeImage(png(300, 200)))!;
      expect((out.width, out.height), (300, 200));
    });

    test('투명 배경은 흰 바탕으로 합성한다 (검게 변하지 않게)', () {
      final out = img.decodeJpg(
        normalizeImage(png(10, 10, transparent: true)),
      )!;
      final px = out.getPixel(5, 5);
      expect(px.r, greaterThan(240));
      expect(px.g, greaterThan(240));
      expect(px.b, greaterThan(240));
    });

    test('이미지가 아닌 바이트는 FormatException', () {
      expect(
        () => normalizeImage(Uint8List.fromList([1, 2, 3, 4])),
        throwsFormatException,
      );
    });
  });

  test('isValidKey — 경로 탈출·다른 확장자 거부', () {
    expect(AttachmentStore.isValidKey('3f2a-uuid_1.jpg'), isTrue);
    expect(AttachmentStore.isValidKey('../secret.jpg'), isFalse);
    expect(AttachmentStore.isValidKey('a/b.jpg'), isFalse);
    expect(AttachmentStore.isValidKey('a.png'), isFalse);
  });

  test('addImage — 로그인 없이도 로컬에 저장되고 업로드 대기 표식이 남는다', () async {
    final key = await store.addImage(png(50, 40));
    expect(key, 'id0.jpg');
    expect(inDir('attachments', key).existsSync(), isTrue);
    expect(inDir('attachments_upload', key).existsSync(), isTrue);
    expect((await store.fileFor(key))!.path, inDir('attachments', key).path);
  });

  test('아직 안 올라간 사진을 빼면 원격 삭제 표식 없이 대기열에서만 빠진다', () async {
    final key = await store.addImage(png(50, 40));
    await store.remove([key]);
    expect(inDir('attachments', key).existsSync(), isFalse);
    expect(inDir('attachments_upload', key).existsSync(), isFalse);
    expect(inDir('attachments_delete', key).existsSync(), isFalse);
  });

  test('이미 올라간(다른 기기) 사진을 빼면 원격 삭제 대기 표식이 남는다', () async {
    await store.remove(['remote1.jpg']);
    expect(inDir('attachments_delete', 'remote1.jpg').existsSync(), isTrue);
  });

  test('캐시에 없고 로그인도 안 됐으면 fileFor 는 null', () async {
    expect(await store.fileFor('nowhere.jpg'), isNull);
    expect(await store.fileFor('../escape.jpg'), isNull);
  });
}
