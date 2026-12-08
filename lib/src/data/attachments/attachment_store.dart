import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

/// 할 일 참고 사진의 저장소 — 로컬 캐시 + Supabase Storage.
///
/// 키 모델: 할 일([Todo.attachments])에는 `'<uuid>.jpg'` 키만 저장된다. 키는 사용자와
/// 무관하고, 원격 경로는 `todo-attachments/<auth.uid()>/<키>` 다 (RLS 가 첫 폴더 =
/// 본인 uid 만 허용 — `supabase/schema.sql` 24번).
///
/// 오프라인 우선:
/// - 추가 — 축소·JPEG 변환 후 **로컬에 먼저 저장**하고 "업로드 대기" 표식을 남긴다.
///   화면에는 바로 보이고, 업로드는 [flushPending] 이 로그인·네트워크가 될 때 처리.
/// - 삭제 — 로컬 파일을 지우고 "원격 삭제 대기" 표식을 남긴다 (오프라인이어도 유실 X).
/// - 읽기 — 로컬 캐시에 있으면 그것, 없으면 원격에서 받아 캐시에 저장 (다른 기기 사진).
class AttachmentStore {
  AttachmentStore({
    required Future<Directory> Function() rootDir,
    SupabaseClient? Function()? client,
    String Function()? idGen,
  }) : _rootDir = rootDir,
       _client = client ?? (() => null),
       _idGen = idGen ?? const Uuid().v4;

  static const bucket = 'todo-attachments';

  /// 긴 변 최대 픽셀. 참고용 사진이라 이 이상은 용량만 키운다.
  static const maxSide = 1600;

  final Future<Directory> Function() _rootDir;
  final SupabaseClient? Function() _client;
  final String Function() _idGen;

  bool _flushing = false;
  bool _flushAgain = false;

  Future<Directory> _dir(String name) async {
    final root = await _rootDir();
    final d = Directory(p.join(root.path, name));
    if (!d.existsSync()) await d.create(recursive: true);
    return d;
  }

  Future<Directory> get _cacheDir => _dir('attachments');
  Future<Directory> get _uploadQueue => _dir('attachments_upload');
  Future<Directory> get _deleteQueue => _dir('attachments_delete');

  /// 키가 경로를 벗어나지 못하게 — 원격에서 온 임의 문자열 방어.
  static bool isValidKey(String key) =>
      RegExp(r'^[A-Za-z0-9_-]+\.jpg$').hasMatch(key);

  /// 원본 이미지 바이트 → 키. 디코드 불가면 [FormatException].
  Future<String> addImage(Uint8List bytes) async {
    final jpeg = await Isolate.run(() => normalizeImage(bytes));
    final key = '${_idGen()}.jpg';
    await File(p.join((await _cacheDir).path, key)).writeAsBytes(jpeg);
    await File(p.join((await _uploadQueue).path, key)).writeAsString('');
    unawaited(flushPending());
    return key;
  }

  /// 로컬 캐시 파일. 없으면 원격에서 받아 캐시한다. 받을 수 없으면 null.
  Future<File?> fileFor(String key) async {
    if (!isValidKey(key)) return null;
    final file = File(p.join((await _cacheDir).path, key));
    if (file.existsSync()) return file;
    final client = _client();
    final uid = client?.auth.currentUser?.id;
    if (client == null || uid == null) return null;
    try {
      final bytes = await client.storage.from(bucket).download('$uid/$key');
      await file.writeAsBytes(bytes);
      return file;
    } catch (e) {
      debugPrint('[attachments] 다운로드 실패 $key: $e');
      return null;
    }
  }

  /// 사진 삭제 — 로컬 즉시, 원격은 대기열로.
  Future<void> remove(Iterable<String> keys) async {
    final cache = await _cacheDir;
    final up = await _uploadQueue;
    final del = await _deleteQueue;
    for (final key in keys) {
      if (!isValidKey(key)) continue;
      final local = File(p.join(cache.path, key));
      if (local.existsSync()) await local.delete();
      final pendingUp = File(p.join(up.path, key));
      if (pendingUp.existsSync()) {
        // 아직 안 올라간 사진 — 원격에 지울 것도 없다.
        await pendingUp.delete();
        continue;
      }
      await File(p.join(del.path, key)).writeAsString('');
    }
    unawaited(flushPending());
  }

  /// 업로드·원격 삭제 대기열 처리. 로그인 안 됐거나 실패한 건은 다음 기회로 남긴다.
  Future<void> flushPending() async {
    if (_flushing) {
      _flushAgain = true;
      return;
    }
    _flushing = true;
    try {
      do {
        _flushAgain = false;
        await _flushOnce();
      } while (_flushAgain);
    } finally {
      _flushing = false;
    }
  }

  Future<void> _flushOnce() async {
    final client = _client();
    final uid = client?.auth.currentUser?.id;
    if (client == null || uid == null) return;
    final storage = client.storage.from(bucket);
    final cache = await _cacheDir;

    for (final marker in (await _uploadQueue).listSync().whereType<File>()) {
      final key = p.basename(marker.path);
      final local = File(p.join(cache.path, key));
      if (!isValidKey(key) || !local.existsSync()) {
        await marker.delete();
        continue;
      }
      try {
        await storage.uploadBinary(
          '$uid/$key',
          await local.readAsBytes(),
          fileOptions: const FileOptions(
            contentType: 'image/jpeg',
            upsert: true,
          ),
        );
        await marker.delete();
      } catch (e) {
        debugPrint('[attachments] 업로드 실패 $key (다음에 재시도): $e');
      }
    }

    final deletes = (await _deleteQueue).listSync().whereType<File>().toList();
    if (deletes.isEmpty) return;
    try {
      await storage.remove([
        for (final m in deletes) '$uid/${p.basename(m.path)}',
      ]);
      for (final m in deletes) {
        await m.delete();
      }
    } catch (e) {
      debugPrint('[attachments] 원격 삭제 실패 (다음에 재시도): $e');
    }
  }
}

/// 이미지 바이트 → 방향 보정·축소된 JPEG. 디코드 불가면 [FormatException].
/// (isolate 에서 돌리므로 최상위 함수.)
Uint8List normalizeImage(Uint8List bytes) {
  final decoded = img.decodeImage(bytes);
  if (decoded == null) {
    throw const FormatException('이미지를 읽을 수 없습니다');
  }
  var image = img.bakeOrientation(decoded);
  final longest = image.width > image.height ? image.width : image.height;
  if (longest > AttachmentStore.maxSide) {
    image = image.width >= image.height
        ? img.copyResize(image, width: AttachmentStore.maxSide)
        : img.copyResize(image, height: AttachmentStore.maxSide);
  }
  // 투명 배경(PNG 스크린샷 등)은 JPEG 에서 검게 변하므로 흰 바탕에 합성한다.
  if (image.numChannels == 4) {
    final bg = img.Image(width: image.width, height: image.height);
    img.fill(bg, color: img.ColorRgb8(255, 255, 255));
    img.compositeImage(bg, image);
    image = bg;
  }
  return img.encodeJpg(image, quality: 85);
}
