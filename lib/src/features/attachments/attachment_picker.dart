import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';
import 'package:pasteboard/pasteboard.dart';

import '../../core/platform.dart';
import 'attachment_providers.dart';

/// 사진을 가져오는 경로.
enum AttachmentSource {
  /// 모바일 갤러리 / 데스크탑 파일 선택 (여러 장).
  gallery,

  /// 모바일 카메라.
  camera,

  /// 클립보드의 이미지(스크린샷 복사) 또는 복사한 이미지 파일.
  clipboard,
}

/// 플랫폼별로 노출할 경로 목록 (메뉴 순서).
List<AttachmentSource> availableAttachmentSources() => AppPlatform.isMobile
    ? const [AttachmentSource.gallery, AttachmentSource.camera]
    : const [AttachmentSource.gallery, AttachmentSource.clipboard];

String attachmentSourceLabel(AttachmentSource s) => switch (s) {
  AttachmentSource.gallery => AppPlatform.isMobile ? '갤러리에서 선택' : '파일에서 선택',
  AttachmentSource.camera => '사진 찍기',
  AttachmentSource.clipboard => '클립보드에서 붙여넣기',
};

IconData attachmentSourceIcon(AttachmentSource s) => switch (s) {
  AttachmentSource.gallery =>
    AppPlatform.isMobile
        ? Icons.photo_library_outlined
        : Icons.folder_open_outlined,
  AttachmentSource.camera => Icons.photo_camera_outlined,
  AttachmentSource.clipboard => Icons.content_paste_rounded,
};

const _imageExtensions = {
  '.jpg',
  '.jpeg',
  '.png',
  '.gif',
  '.webp',
  '.bmp',
  '.heic',
  '.tif',
  '.tiff',
};

/// 파일 경로가 이미지 확장자인지 (끌어놓기·클립보드 파일 거르기용).
bool looksLikeImagePath(String path) {
  final dot = path.lastIndexOf('.');
  if (dot < 0) return false;
  return _imageExtensions.contains(path.substring(dot).toLowerCase());
}

/// [source] 에서 이미지 원본 바이트들을 가져온다. 취소·없음이면 빈 목록.
Future<List<Uint8List>> pickAttachmentBytes(AttachmentSource source) async {
  final picker = ImagePicker();
  switch (source) {
    case AttachmentSource.gallery:
      final files = await picker.pickMultiImage();
      return [for (final f in files) await f.readAsBytes()];
    case AttachmentSource.camera:
      final f = await picker.pickImage(source: ImageSource.camera);
      return f == null ? const [] : [await f.readAsBytes()];
    case AttachmentSource.clipboard:
      final image = await Pasteboard.image;
      if (image != null && image.isNotEmpty) return [image];
      final paths = await Pasteboard.files();
      return [
        for (final path in paths.where(looksLikeImagePath))
          await File(path).readAsBytes(),
      ];
  }
}

/// 원본 바이트들을 저장소에 넣고 새 키 목록을 돌려준다. 읽을 수 없는 이미지는
/// 건너뛰고 스낵바로 알린다. (편집 시트·상세 화면이 공유하는 단일 경로.)
Future<List<String>> storeAttachments(
  WidgetRef ref,
  ScaffoldMessengerState? messenger,
  List<Uint8List> images,
) async {
  final store = ref.read(attachmentStoreProvider);
  final keys = <String>[];
  var failed = 0;
  for (final bytes in images) {
    try {
      keys.add(await store.addImage(bytes));
    } catch (e) {
      debugPrint('[attachments] 저장 실패: $e');
      failed++;
    }
  }
  if (failed > 0) {
    messenger?.showSnackBar(
      SnackBar(
        content: Text('사진 $failed장을 읽지 못했어요. 다른 형식으로 시도해 주세요.'),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }
  return keys;
}
